//! jawn-geom: the Design geometry and Tier-1 route motion primitives.
//!
//! Pure, dependency-free geometry: a profile swept along a 3D path, axis-aligned
//! envelope clearance and interference, point-mass centre of gravity and the
//! steady-segment route/grade motion profile the Design analysis registry
//! exposes as `route_motion`. Every length is millimetres and every mass is
//! kilograms, matching lib/JawnOS/Domain/Design/Pack/Vehicle.pm and the
//! `route_motion` primitive in lib/JawnOS/Domain/Design/Analysis.pm.

#![forbid(unsafe_code)]

pub const GRAVITY: f64 = 9.80665;
pub const PI: f64 = 3.141592653589793;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Point3 {
    pub x: f64,
    pub y: f64,
    pub z: f64,
}

impl Point3 {
    pub fn new(x: f64, y: f64, z: f64) -> Self {
        Point3 { x, y, z }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Envelope {
    pub x: f64,
    pub y: f64,
    pub z: f64,
    pub w: f64,
    pub h: f64,
    pub d: f64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Profile {
    Round { diameter_mm: f64, wall_mm: f64 },
    Square { side_mm: f64, wall_mm: f64 },
    Rect { width_mm: f64, height_mm: f64, wall_mm: f64 },
    Flat { width_mm: f64, thickness_mm: f64 },
}

impl Profile {
    /// Cross-sectional area in square millimetres. A positive wall makes the
    /// round, square and rectangular profiles hollow.
    pub fn area_mm2(&self) -> Option<f64> {
        match *self {
            Profile::Round { diameter_mm, wall_mm } => {
                if diameter_mm <= 0.0 {
                    return None;
                }
                let inner = if wall_mm > 0.0 && diameter_mm > 2.0 * wall_mm {
                    diameter_mm - 2.0 * wall_mm
                } else {
                    0.0
                };
                Some(PI / 4.0 * (diameter_mm * diameter_mm - inner * inner))
            }
            Profile::Square { side_mm, wall_mm } => {
                if side_mm <= 0.0 {
                    return None;
                }
                let inner = if wall_mm > 0.0 && side_mm > 2.0 * wall_mm {
                    side_mm - 2.0 * wall_mm
                } else {
                    0.0
                };
                Some(side_mm * side_mm - inner * inner)
            }
            Profile::Rect { width_mm, height_mm, wall_mm } => {
                if width_mm <= 0.0 || height_mm <= 0.0 {
                    return None;
                }
                let mut area = width_mm * height_mm;
                if wall_mm > 0.0 {
                    let iw = (width_mm - 2.0 * wall_mm).max(0.0);
                    let ih = (height_mm - 2.0 * wall_mm).max(0.0);
                    area -= iw * ih;
                }
                Some(area)
            }
            Profile::Flat { width_mm, thickness_mm } => {
                if width_mm <= 0.0 || thickness_mm <= 0.0 {
                    return None;
                }
                Some(width_mm * thickness_mm)
            }
        }
    }

    /// Half of the largest profile extent, used to grow the path envelope.
    pub fn half_extent_mm(&self) -> f64 {
        match *self {
            Profile::Round { diameter_mm, .. } => diameter_mm / 2.0,
            Profile::Square { side_mm, .. } => side_mm / 2.0,
            Profile::Rect { width_mm, height_mm, .. } => width_mm.max(height_mm) / 2.0,
            Profile::Flat { width_mm, thickness_mm } => width_mm.max(thickness_mm) / 2.0,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Sweep {
    pub length_mm: f64,
    pub area_mm2: f64,
    pub volume_mm3: f64,
    pub mass_kg: f64,
    pub centroid: Point3,
    pub envelope: Envelope,
    pub segment_count: usize,
}

/// Sweep a profile along a polyline path: centreline length, volume, mass from
/// the density, the length-weighted centroid and the enclosing envelope.
pub fn sweep(profile: Profile, path: &[Point3], density_kg_m3: f64) -> Option<Sweep> {
    if path.len() < 2 {
        return None;
    }
    let area = profile.area_mm2()?;
    let density = if density_kg_m3 > 0.0 { density_kg_m3 } else { 0.0 };
    let (mut length, mut sx, mut sy, mut sz) = (0.0, 0.0, 0.0, 0.0);
    let p0 = path[0];
    let (mut minx, mut miny, mut minz) = (p0.x, p0.y, p0.z);
    let (mut maxx, mut maxy, mut maxz) = (p0.x, p0.y, p0.z);
    for pair in path.windows(2) {
        let (a, b) = (pair[0], pair[1]);
        let dx = b.x - a.x;
        let dy = b.y - a.y;
        let dz = b.z - a.z;
        let seg = (dx * dx + dy * dy + dz * dz).sqrt();
        length += seg;
        sx += seg * (a.x + b.x) / 2.0;
        sy += seg * (a.y + b.y) / 2.0;
        sz += seg * (a.z + b.z) / 2.0;
        for p in [a, b] {
            minx = minx.min(p.x);
            miny = miny.min(p.y);
            minz = minz.min(p.z);
            maxx = maxx.max(p.x);
            maxy = maxy.max(p.y);
            maxz = maxz.max(p.z);
        }
    }
    if length <= 0.0 {
        return None;
    }
    let volume = area * length;
    let mass = volume * 1e-9 * density;
    let half = profile.half_extent_mm();
    let envelope = Envelope {
        x: minx - half,
        y: miny - half,
        z: minz - half,
        w: (maxx - minx) + 2.0 * half,
        h: (maxy - miny) + 2.0 * half,
        d: (maxz - minz) + 2.0 * half,
    };
    Some(Sweep {
        length_mm: length,
        area_mm2: area,
        volume_mm3: volume,
        mass_kg: mass,
        centroid: Point3::new(sx / length, sy / length, sz / length),
        envelope,
        segment_count: path.len() - 1,
    })
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BoxPair {
    pub interference: bool,
    pub overlap_mm: f64,
    pub overlap_volume_mm3: f64,
    pub clearance_mm: f64,
}

/// Axis-aligned envelope pair: whether the boxes overlap (and by how much) or
/// the gap between them in millimetres.
pub fn envelope_pair(a: &Envelope, b: &Envelope) -> BoxPair {
    let minx = ((a.x + a.w) - b.x).min((b.x + b.w) - a.x);
    let miny = ((a.y + a.h) - b.y).min((b.y + b.h) - a.y);
    let minz = ((a.z + a.d) - b.z).min((b.z + b.d) - a.z);
    if minx > 0.0 && miny > 0.0 && minz > 0.0 {
        let depth = minx.min(miny).min(minz);
        return BoxPair {
            interference: true,
            overlap_mm: depth,
            overlap_volume_mm3: minx * miny * minz,
            clearance_mm: 0.0,
        };
    }
    let gx = gap(a.x, a.x + a.w, b.x, b.x + b.w);
    let gy = gap(a.y, a.y + a.h, b.y, b.y + b.h);
    let gz = gap(a.z, a.z + a.d, b.z, b.z + b.d);
    BoxPair {
        interference: false,
        overlap_mm: 0.0,
        overlap_volume_mm3: 0.0,
        clearance_mm: (gx * gx + gy * gy + gz * gz).sqrt(),
    }
}

fn gap(a_min: f64, a_max: f64, b_min: f64, b_max: f64) -> f64 {
    if a_min > b_max {
        a_min - b_max
    } else if b_min > a_max {
        b_min - a_max
    } else {
        0.0
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MassItem {
    pub mass_kg: f64,
    pub position: Point3,
}

/// Point-mass roll-up: total mass and the mass-weighted centre of gravity.
pub fn mass_cg(items: &[MassItem]) -> Option<(f64, Point3)> {
    let (mut total, mut sx, mut sy, mut sz) = (0.0, 0.0, 0.0, 0.0);
    for item in items {
        total += item.mass_kg;
        sx += item.mass_kg * item.position.x;
        sy += item.mass_kg * item.position.y;
        sz += item.mass_kg * item.position.z;
    }
    if total <= 0.0 {
        return None;
    }
    Some((total, Point3::new(sx / total, sy / total, sz / total)))
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RouteSegment {
    pub distance_m: f64,
    pub grade: f64,
}

/// Parse a route/grade text: `"distance_m, grade_percent; ..."`.
pub fn parse_route(text: &str) -> Option<Vec<RouteSegment>> {
    let mut segments = Vec::new();
    for part in text.split(|c| c == ';' || c == '\n') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        let mut fields = part.split(',');
        let d_txt = fields.next()?.trim();
        let dist: f64 = d_txt.parse().ok()?;
        if !(dist > 0.0) || !dist.is_finite() {
            return None;
        }
        let grade = match fields.next() {
            Some(g) => {
                let g_txt = g.trim().trim_end_matches('%').trim();
                let pct: f64 = g_txt.parse().ok()?;
                if !pct.is_finite() {
                    return None;
                }
                pct / 100.0
            }
            None => 0.0,
        };
        if fields.next().is_some() {
            return None;
        }
        segments.push(RouteSegment { distance_m: dist, grade });
    }
    if segments.is_empty() {
        None
    } else {
        Some(segments)
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RouteMotion {
    pub distance_m: f64,
    pub climb_m: f64,
    pub time_s: f64,
    pub avg_speed_ms: f64,
    pub max_speed_ms: f64,
    pub energy_j: f64,
    pub range_m: f64,
    pub segment_count: usize,
}

/// Tier-1 route motion: steady speed on each grade segment. On a segment the
/// drive balances rolling/grade resistance and aerodynamic drag,
/// `P * efficiency = F0 * v + 0.5 * rho * CdA * v^3`; with no drag the closed
/// form `v = P * efficiency / F0` is the same steady state the ODE converges
/// to. Energy is force times distance divided by efficiency.
#[allow(clippy::too_many_arguments)]
pub fn route_motion(
    segments: &[RouteSegment],
    system_mass_kg: f64,
    motor_power_w: f64,
    efficiency: f64,
    rolling_coefficient: f64,
    drag_area_m2: f64,
    air_density_kg_m3: f64,
    speed_limit_ms: f64,
    battery_energy_j: f64,
) -> Option<RouteMotion> {
    if segments.is_empty()
        || !(system_mass_kg > 0.0)
        || !(motor_power_w > 0.0)
        || !(efficiency > 0.0)
        || efficiency > 1.0
    {
        return None;
    }
    let mech = motor_power_w * efficiency;
    let a3 = if drag_area_m2 > 0.0 && air_density_kg_m3 > 0.0 {
        0.5 * air_density_kg_m3 * drag_area_m2
    } else {
        0.0
    };
    let (mut dist_total, mut time_total, mut climb, mut energy, mut vmax) =
        (0.0, 0.0, 0.0, 0.0, 0.0_f64);
    for seg in segments {
        let f0 = system_mass_kg * GRAVITY * (rolling_coefficient + seg.grade);
        if !(f0 > 0.0) {
            return None;
        }
        let mut v = if a3 > 0.0 {
            let (mut lo, mut hi) = (0.0_f64, 1.0_f64);
            while a3 * hi.powi(3) + f0 * hi < mech && hi < 1e6 {
                hi *= 2.0;
            }
            for _ in 0..80 {
                let mid = (lo + hi) / 2.0;
                if a3 * mid.powi(3) + f0 * mid < mech {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            (lo + hi) / 2.0
        } else {
            mech / f0
        };
        if speed_limit_ms > 0.0 && v > speed_limit_ms {
            v = speed_limit_ms;
        }
        if !(v > 0.0) {
            return None;
        }
        let t = seg.distance_m / v;
        let f = f0 + a3 * v * v;
        dist_total += seg.distance_m;
        time_total += t;
        climb += seg.distance_m * seg.grade;
        energy += f * seg.distance_m / efficiency;
        if v > vmax {
            vmax = v;
        }
    }
    let avg = if time_total > 0.0 { dist_total / time_total } else { 0.0 };
    let range_m = if battery_energy_j > 0.0 && energy > 0.0 {
        battery_energy_j * (dist_total / energy)
    } else {
        0.0
    };
    Some(RouteMotion {
        distance_m: dist_total,
        climb_m: climb,
        time_s: time_total,
        avg_speed_ms: avg,
        max_speed_ms: vmax,
        energy_j: energy,
        range_m,
        segment_count: segments.len(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(a: f64, b: f64, tol: f64) {
        assert!((a - b).abs() <= tol, "expected {b}, got {a} (tol {tol})");
    }

    #[test]
    fn sweeps_a_straight_round_tube() {
        let path = [Point3::new(0.0, 0.0, 0.0), Point3::new(1000.0, 0.0, 0.0)];
        let sw = sweep(Profile::Round { diameter_mm: 25.0, wall_mm: 2.0 }, &path, 7850.0).unwrap();
        close(sw.length_mm, 1000.0, 1e-9);
        let area = PI / 4.0 * (625.0 - 441.0);
        close(sw.area_mm2, area, 1e-9);
        close(sw.volume_mm3, area * 1000.0, 1e-6);
        close(sw.mass_kg, area * 1000.0 * 1e-9 * 7850.0, 1e-9);
        close(sw.centroid.x, 500.0, 1e-9);
        close(sw.envelope.x, -12.5, 1e-9);
        close(sw.envelope.w, 1025.0, 1e-9);
        assert_eq!(sw.segment_count, 1);
    }

    #[test]
    fn sweeps_a_bent_path_length_weighted() {
        let path = [Point3::new(0.0, 0.0, 0.0), Point3::new(300.0, 400.0, 0.0), Point3::new(300.0, 400.0, 500.0)];
        let sw = sweep(Profile::Flat { width_mm: 20.0, thickness_mm: 5.0 }, &path, 2700.0).unwrap();
        close(sw.length_mm, 1000.0, 1e-9);
        close(sw.area_mm2, 100.0, 1e-9);
        close(sw.mass_kg, 100.0 * 1000.0 * 1e-9 * 2700.0, 1e-9);
        // first segment (500 mm) midpoint (150,200,0); second (500 mm) midpoint (300,400,250)
        close(sw.centroid.x, 225.0, 1e-9);
        close(sw.centroid.y, 300.0, 1e-9);
        close(sw.centroid.z, 125.0, 1e-9);
        assert_eq!(sw.segment_count, 2);
    }

    #[test]
    fn rejects_zero_length_and_bad_profiles() {
        let path = [Point3::new(5.0, 5.0, 5.0), Point3::new(5.0, 5.0, 5.0)];
        assert!(sweep(Profile::Round { diameter_mm: 25.0, wall_mm: 0.0 }, &path, 7850.0).is_none());
        assert!(sweep(Profile::Round { diameter_mm: 0.0, wall_mm: 0.0 }, &[Point3::new(0.0, 0.0, 0.0), Point3::new(1.0, 0.0, 0.0)], 7850.0).is_none());
        assert!(Profile::Square { side_mm: 20.0, wall_mm: 2.0 }.area_mm2().unwrap() > 0.0);
    }

    #[test]
    fn envelope_pairs_report_overlap_and_clearance() {
        let a = Envelope { x: 0.0, y: 0.0, z: 0.0, w: 100.0, h: 100.0, d: 100.0 };
        let overlap = Envelope { x: 90.0, y: 95.0, z: 0.0, w: 100.0, h: 100.0, d: 100.0 };
        let pair = envelope_pair(&a, &overlap);
        assert!(pair.interference);
        close(pair.overlap_mm, 5.0, 1e-9);
        close(pair.overlap_volume_mm3, 10.0 * 5.0 * 100.0, 1e-9);
        let apart = Envelope { x: 130.0, y: 140.0, z: 0.0, w: 100.0, h: 100.0, d: 100.0 };
        let gap_pair = envelope_pair(&a, &apart);
        assert!(!gap_pair.interference);
        close(gap_pair.clearance_mm, 50.0, 1e-9);
    }

    #[test]
    fn mass_cg_rolls_up_point_masses() {
        let items = [
            MassItem { mass_kg: 2.0, position: Point3::new(0.0, 0.0, 0.0) },
            MassItem { mass_kg: 3.0, position: Point3::new(100.0, 50.0, 0.0) },
        ];
        let (mass, cg) = mass_cg(&items).unwrap();
        close(mass, 5.0, 1e-9);
        close(cg.x, 60.0, 1e-9);
        close(cg.y, 30.0, 1e-9);
        assert!(mass_cg(&[]).is_none());
    }

    #[test]
    fn route_motion_matches_the_golden_ride() {
        let segments = parse_route("1000, 0; 500, 5").unwrap();
        let m = route_motion(&segments, 100.0, 250.0, 0.8, 0.012, 0.0, 1.2, 0.0, 0.0).unwrap();
        close(m.distance_m, 1500.0, 1e-9);
        close(m.climb_m, 25.0, 1e-9);
        let f0_flat = 100.0 * GRAVITY * 0.012;
        let v_flat = 250.0 * 0.8 / f0_flat;
        let f0_hill = 100.0 * GRAVITY * (0.012 + 0.05);
        let v_hill = 250.0 * 0.8 / f0_hill;
        let t = 1000.0 / v_flat + 500.0 / v_hill;
        close(m.time_s, t, 1e-6);
        close(m.avg_speed_ms, 1500.0 / t, 1e-6);
        close(m.max_speed_ms, v_flat, 1e-9);
        let energy = 250.0 * t;
        close(m.energy_j, energy, 1e-4);
    }

    #[test]
    fn route_motion_drag_solves_the_same_steady_state() {
        let segments = parse_route("1000, 0").unwrap();
        let m = route_motion(&segments, 100.0, 250.0, 0.8, 0.012, 0.5, 1.2, 0.0, 0.0).unwrap();
        let f0 = 100.0 * GRAVITY * 0.012;
        let resume = 0.5 * 1.2 * 0.5 * m.avg_speed_ms.powi(3) + f0 * m.avg_speed_ms;
        close(resume, 250.0 * 0.8, 1e-4);
        assert!(m.avg_speed_ms < 250.0 * 0.8 / f0);
    }
}
