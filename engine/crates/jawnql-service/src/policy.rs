//! Power-aware runtime policy for jawnqld (slice 6 part 2, job 706,
//! docs/jawnql.md decision 17): adaptive page-cache sizing by device class and
//! battery state, maintenance gating, and the bounded LRU page cache the
//! daemon shares between sessions.
//!
//! The policy is a pure function of (device class, power state) so the daemon,
//! the phone foreground service and the tests all agree on the numbers. The
//! cache is byte-bounded and never stores a page larger than its capacity, so
//! a battery drop can shrink it without ever refusing a page it just read.

use std::collections::{BTreeMap, VecDeque};

/// Bytes in one MiB (cache sizes are expressed in whole MiB).
pub const MIB: usize = 1024 * 1024;

/// Device class the service runs on (decision 11): hub, member or leaf.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeviceClass {
    /// Always-on server/hub with full history and the largest cache.
    Server,
    /// Laptop/desktop member: core plus working set.
    Member,
    /// Phone/battery leaf: recent window and outbox.
    Leaf,
}

impl Default for DeviceClass {
    fn default() -> Self {
        DeviceClass::Member
    }
}

impl DeviceClass {
    /// Parse a `--device-class` value (`server`/`hub`, `member`/`laptop`/
    /// `desktop`, `leaf`/`phone`).
    pub fn from_config(text: &str) -> Result<Self, String> {
        match text.trim().to_ascii_lowercase().as_str() {
            "server" | "hub" => Ok(DeviceClass::Server),
            "member" | "laptop" | "desktop" => Ok(DeviceClass::Member),
            "leaf" | "phone" => Ok(DeviceClass::Leaf),
            other => Err(format!(
                "unknown device class '{other}' (expected server, member or leaf)"
            )),
        }
    }

    /// Stable config name.
    pub fn as_str(&self) -> &'static str {
        match self {
            DeviceClass::Server => "server",
            DeviceClass::Member => "member",
            DeviceClass::Leaf => "leaf",
        }
    }
}

/// Power source the service observes. A phone reports `Battery(percent)`;
/// mains and charging machines may run expensive maintenance.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PowerState {
    /// On mains power.
    Mains,
    /// On battery and charging.
    Charging,
    /// On battery at `percent` charge (0-100).
    Battery(u8),
}

impl Default for PowerState {
    fn default() -> Self {
        PowerState::Mains
    }
}

impl PowerState {
    /// True when running from a battery (charging or not).
    pub fn is_battery(&self) -> bool {
        matches!(self, PowerState::Battery(_))
    }

    /// Battery percentage when on battery.
    pub fn percent(&self) -> Option<u8> {
        match self {
            PowerState::Battery(percent) => Some(*percent),
            _ => None,
        }
    }

    /// True when the machine is on external power (maintenance allowed).
    pub fn on_external_power(&self) -> bool {
        matches!(self, PowerState::Mains | PowerState::Charging)
    }

    /// Parse a `--power` value (`mains`/`ac`, `charging`, `battery` or
    /// `battery:<percent>`).
    pub fn from_config(text: &str) -> Result<Self, String> {
        match text.trim().to_ascii_lowercase().as_str() {
            "mains" | "ac" => Ok(PowerState::Mains),
            "charging" => Ok(PowerState::Charging),
            "battery" => Ok(PowerState::Battery(100)),
            other => match other.strip_prefix("battery:") {
                Some(percent) => percent
                    .parse::<u8>()
                    .map(|p| PowerState::Battery(p.min(100)))
                    .map_err(|_| format!("battery percent must be 0-100 (got '{other}')")),
                None => Err(format!(
                    "unknown power state '{text}' (expected mains, charging or battery:<percent>)"
                )),
            },
        }
    }

    /// Stable config text (round-trips through [`PowerState::from_config`]).
    pub fn as_config(&self) -> String {
        match self {
            PowerState::Mains => "mains".to_string(),
            PowerState::Charging => "charging".to_string(),
            PowerState::Battery(percent) => format!("battery:{percent}"),
        }
    }
}

/// The resolved policy for one device class and power state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CachePolicy {
    /// Device class the policy was computed for.
    pub device_class: DeviceClass,
    /// Power state the policy was computed for.
    pub power: PowerState,
    /// Page cache capacity in bytes.
    pub cache_bytes: usize,
    /// Whether expensive maintenance (compaction, high-level recompression,
    /// backups, index rebuilds) may run now (decision 17).
    pub maintenance_allowed: bool,
    /// Whether the interactive write path may spend CPU on compression; off
    /// on battery, where a fast codec or none is preferred.
    pub interactive_compression: bool,
}

/// Page cache capacity in bytes for a device class and power state.
///
/// Server/member start at 512/128 MiB on mains, leaf at 32 MiB. On battery the
/// cache halves at 50-100%, quarters below 50% and eighths below 20%, never
/// under 1 MiB.
pub fn page_cache_bytes(class: DeviceClass, power: PowerState) -> usize {
    let base_mib = match class {
        DeviceClass::Server => 512,
        DeviceClass::Member => 128,
        DeviceClass::Leaf => 32,
    };
    let base = base_mib * MIB;
    match power {
        PowerState::Mains | PowerState::Charging => base,
        PowerState::Battery(percent) => {
            let divisor = if percent < 20 {
                8
            } else if percent < 50 {
                4
            } else {
                2
            };
            (base / divisor).max(MIB)
        }
    }
}

/// Whether expensive maintenance may run now.
pub fn maintenance_allowed(power: PowerState) -> bool {
    power.on_external_power()
}

/// Whether the interactive write path may compress.
pub fn interactive_compression(power: PowerState) -> bool {
    power.on_external_power()
}

/// Resolve the full policy for a class and power state.
pub fn policy_for(class: DeviceClass, power: PowerState) -> CachePolicy {
    CachePolicy {
        device_class: class,
        power,
        cache_bytes: page_cache_bytes(class, power),
        maintenance_allowed: maintenance_allowed(power),
        interactive_compression: interactive_compression(power),
    }
}

/// A bounded LRU page cache keyed by page number, sized in bytes.
#[derive(Debug, Default)]
pub struct PageCache {
    capacity_bytes: usize,
    used_bytes: usize,
    pages: BTreeMap<u64, Vec<u8>>,
    order: VecDeque<u64>,
    hits: u64,
    misses: u64,
    evictions: u64,
}

impl PageCache {
    /// A cache holding at most `capacity_bytes` of page bytes.
    pub fn new(capacity_bytes: usize) -> Self {
        PageCache {
            capacity_bytes,
            ..PageCache::default()
        }
    }

    /// Configured capacity in bytes.
    pub fn capacity_bytes(&self) -> usize {
        self.capacity_bytes
    }

    /// Bytes currently cached.
    pub fn used_bytes(&self) -> usize {
        self.used_bytes
    }

    /// Pages currently cached.
    pub fn len(&self) -> usize {
        self.pages.len()
    }

    /// Whether the cache is empty.
    pub fn is_empty(&self) -> bool {
        self.pages.is_empty()
    }

    /// Cache hits since creation or `clear`.
    pub fn hits(&self) -> u64 {
        self.hits
    }

    /// Cache misses since creation or `clear`.
    pub fn misses(&self) -> u64 {
        self.misses
    }

    /// Evictions forced by capacity since creation or `clear`.
    pub fn evictions(&self) -> u64 {
        self.evictions
    }

    /// Hit rate as a whole percentage (0 when nothing was looked up).
    pub fn hit_rate_percent(&self) -> u64 {
        let lookups = self.hits + self.misses;
        if lookups == 0 {
            return 0;
        }
        (self.hits * 100) / lookups
    }

    /// Look up a page, recording a hit or miss and refreshing its recency.
    pub fn get(&mut self, page: u64) -> Option<&[u8]> {
        if self.pages.contains_key(&page) {
            self.hits += 1;
            self.touch(page);
            self.pages.get(&page).map(|bytes| bytes.as_slice())
        } else {
            self.misses += 1;
            None
        }
    }

    /// Insert (or replace) a page, evicting least-recently-used pages until it
    /// fits. A page larger than the whole cache is ignored (never cached).
    pub fn insert(&mut self, page: u64, bytes: Vec<u8>) {
        if bytes.len() > self.capacity_bytes {
            return;
        }
        if let Some(old) = self.pages.remove(&page) {
            self.used_bytes -= old.len();
            self.remove_from_order(page);
        }
        while self.used_bytes + bytes.len() > self.capacity_bytes {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(old) = self.pages.remove(&oldest) {
                self.used_bytes -= old.len();
                self.evictions += 1;
            }
        }
        self.used_bytes += bytes.len();
        self.pages.insert(page, bytes);
        self.order.push_back(page);
    }

    /// Change the capacity, evicting pages until the cache fits.
    pub fn set_capacity(&mut self, capacity_bytes: usize) {
        self.capacity_bytes = capacity_bytes;
        while self.used_bytes > self.capacity_bytes {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(old) = self.pages.remove(&oldest) {
                self.used_bytes -= old.len();
                self.evictions += 1;
            }
        }
    }

    /// Drop every page (counters stay).
    pub fn clear(&mut self) {
        self.pages.clear();
        self.order.clear();
        self.used_bytes = 0;
    }

    fn touch(&mut self, page: u64) {
        self.remove_from_order(page);
        self.order.push_back(page);
    }

    fn remove_from_order(&mut self, page: u64) {
        if let Some(pos) = self.order.iter().position(|p| *p == page) {
            self.order.remove(pos);
        }
    }
}

/// A page cache whose capacity follows the device class and battery state.
#[derive(Debug)]
pub struct AdaptiveCache {
    device_class: DeviceClass,
    power: PowerState,
    cache: PageCache,
    adjustments: u64,
}

impl AdaptiveCache {
    /// Build a cache sized for the current class and power state.
    pub fn new(device_class: DeviceClass, power: PowerState) -> Self {
        let policy = policy_for(device_class, power);
        AdaptiveCache {
            device_class,
            power,
            cache: PageCache::new(policy.cache_bytes),
            adjustments: 0,
        }
    }

    /// The current resolved policy.
    pub fn policy(&self) -> CachePolicy {
        policy_for(self.device_class, self.power)
    }

    /// Device class.
    pub fn device_class(&self) -> DeviceClass {
        self.device_class
    }

    /// Power state.
    pub fn power(&self) -> PowerState {
        self.power
    }

    /// Adopt a new power state, resizing the cache to the new policy.
    pub fn observe_power(&mut self, power: PowerState) -> CachePolicy {
        self.power = power;
        let policy = self.policy();
        self.cache.set_capacity(policy.cache_bytes);
        self.adjustments += 1;
        policy
    }

    /// Whether maintenance is allowed under the current policy.
    pub fn maintenance_allowed(&self) -> bool {
        self.policy().maintenance_allowed
    }

    /// How many power observations resized the cache.
    pub fn adjustments(&self) -> u64 {
        self.adjustments
    }

    /// The wrapped cache (read-only).
    pub fn cache(&self) -> &PageCache {
        &self.cache
    }

    /// The wrapped cache (mutable).
    pub fn cache_mut(&mut self) -> &mut PageCache {
        &mut self.cache
    }

    /// Consume the wrapper and return the cache.
    pub fn into_cache(self) -> PageCache {
        self.cache
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_class_parses_aliases_and_rejects_unknown() {
        assert_eq!(DeviceClass::from_config("server").unwrap(), DeviceClass::Server);
        assert_eq!(DeviceClass::from_config("HUB").unwrap(), DeviceClass::Server);
        assert_eq!(DeviceClass::from_config("laptop").unwrap(), DeviceClass::Member);
        assert_eq!(DeviceClass::from_config("desktop").unwrap(), DeviceClass::Member);
        assert_eq!(DeviceClass::from_config("phone").unwrap(), DeviceClass::Leaf);
        assert!(DeviceClass::from_config("toaster").is_err());
        assert_eq!(DeviceClass::default(), DeviceClass::Member);
        assert_eq!(DeviceClass::Leaf.as_str(), "leaf");
    }

    #[test]
    fn cache_sizes_shrink_on_battery_and_maintenance_gates_on_power() {
        assert_eq!(page_cache_bytes(DeviceClass::Server, PowerState::Mains), 512 * MIB);
        assert_eq!(page_cache_bytes(DeviceClass::Member, PowerState::Mains), 128 * MIB);
        assert_eq!(page_cache_bytes(DeviceClass::Leaf, PowerState::Mains), 32 * MIB);
        assert_eq!(page_cache_bytes(DeviceClass::Leaf, PowerState::Charging), 32 * MIB);
        assert_eq!(page_cache_bytes(DeviceClass::Leaf, PowerState::Battery(80)), 16 * MIB);
        assert_eq!(page_cache_bytes(DeviceClass::Leaf, PowerState::Battery(40)), 8 * MIB);
        assert_eq!(page_cache_bytes(DeviceClass::Leaf, PowerState::Battery(10)), 4 * MIB);
        assert_eq!(page_cache_bytes(DeviceClass::Server, PowerState::Battery(10)), 64 * MIB);

        assert!(maintenance_allowed(PowerState::Mains));
        assert!(maintenance_allowed(PowerState::Charging));
        assert!(!maintenance_allowed(PowerState::Battery(90)));
        assert!(policy_for(DeviceClass::Member, PowerState::Mains).interactive_compression);
        assert!(!policy_for(DeviceClass::Leaf, PowerState::Battery(90)).interactive_compression);
        assert_eq!(PowerState::Battery(30).percent(), Some(30));
        assert!(!PowerState::Battery(30).on_external_power());
        assert_eq!(PowerState::from_config("ac").unwrap(), PowerState::Mains);
        assert_eq!(PowerState::from_config("Charging").unwrap(), PowerState::Charging);
        assert_eq!(PowerState::from_config("battery:40").unwrap(), PowerState::Battery(40));
        assert_eq!(PowerState::Battery(40).as_config(), "battery:40");
        assert_eq!(PowerState::Mains.as_config(), "mains");
        assert!(PowerState::from_config("battery:abc").is_err());
    }

    #[test]
    fn page_cache_tracks_hits_misses_and_evicts_lru() {
        let mut cache = PageCache::new(10);
        assert!(cache.is_empty());
        assert_eq!(cache.hit_rate_percent(), 0);
        assert!(cache.get(1).is_none());
        assert_eq!(cache.misses(), 1);

        cache.insert(1, vec![1u8; 4]);
        cache.insert(2, vec![2u8; 4]);
        assert_eq!(cache.used_bytes(), 8);
        assert_eq!(cache.get(1).unwrap(), &[1u8; 4]);
        assert_eq!(cache.hits(), 1);

        // Page 1 is now most recent; inserting page 3 evicts page 2 (LRU).
        cache.insert(3, vec![3u8; 4]);
        assert!(cache.get(2).is_none());
        assert!(cache.get(1).is_some());
        assert!(cache.get(3).is_some());
        assert_eq!(cache.evictions(), 1);
        assert_eq!(cache.len(), 2);
        assert!(cache.hit_rate_percent() > 0);

        // Oversize pages are never cached.
        cache.insert(9, vec![9u8; 11]);
        assert!(cache.get(9).is_none());
        assert_eq!(cache.used_bytes(), 8);
    }

    #[test]
    fn adaptive_cache_resizes_when_power_changes() {
        let mut adaptive = AdaptiveCache::new(DeviceClass::Leaf, PowerState::Mains);
        assert_eq!(adaptive.cache().capacity_bytes(), 32 * MIB);
        assert!(adaptive.maintenance_allowed());
        adaptive.cache_mut().insert(1, vec![0u8; 8 * MIB]);
        adaptive.cache_mut().insert(2, vec![0u8; 8 * MIB]);
        assert_eq!(adaptive.cache().used_bytes(), 16 * MIB);

        let policy = adaptive.observe_power(PowerState::Battery(30));
        assert_eq!(policy.cache_bytes, 8 * MIB);
        assert!(!policy.maintenance_allowed);
        assert_eq!(adaptive.cache().capacity_bytes(), 8 * MIB);
        assert_eq!(adaptive.cache().used_bytes(), 8 * MIB);
        assert_eq!(adaptive.cache().len(), 1);
        assert_eq!(adaptive.adjustments(), 1);

        adaptive.observe_power(PowerState::Charging);
        assert_eq!(adaptive.cache().capacity_bytes(), 32 * MIB);
        assert!(adaptive.maintenance_allowed());
        assert_eq!(adaptive.adjustments(), 2);
    }
}
