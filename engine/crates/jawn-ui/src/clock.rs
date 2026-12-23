//! The first native Manager screen: Clock (time, next alarm, running timers).
//!
//! It consumes the existing `/manager/clock/state` JSON shape through the
//! in-tree JSON parser and renders a `UiState` on the retained scene. The host
//! polls the state route through a small Manager-side command, ticks the clock
//! on the minute (or once a second while a timer counts down), and never redraws
//! when the rendered state is unchanged.

use std::time::{SystemTime, UNIX_EPOCH};

use crate::geometry::Rect;
use crate::json::{self, Json};
use crate::pixel::Color;
use crate::protocol::{UiItem, UiState};
use crate::text::text_size;

/// Milliseconds since the Unix epoch on this machine.
pub fn system_now_ms() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(duration) => duration.as_millis() as i64,
        Err(_) => 0,
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClockAlarm {
    pub uuid: String,
    pub hour: i32,
    pub minute: i32,
    pub label: String,
    pub enabled: bool,
    pub next_at: i64,
    pub ringing: bool,
    pub snooze_until: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClockTimer {
    pub uuid: String,
    pub label: String,
    pub ends_at: i64,
    pub state: String,
    pub kind: String,
}

/// Local wall-clock fields for the screen.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LocalTime {
    pub year: i32,
    pub month: u32,
    pub day: u32,
    pub hour: i32,
    pub minute: i32,
    pub second: i32,
    /// 0 = Sunday through 6 = Saturday.
    pub weekday: i32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClockScreen {
    pub now_ms: i64,
    pub local: LocalTime,
    pub alarms: Vec<ClockAlarm>,
    pub timers: Vec<ClockTimer>,
    /// True when the Manager state route could not be read.
    pub offline: bool,
}

impl ClockScreen {
    /// An offline screen showing only the house clock.
    pub fn at(now_ms: i64) -> ClockScreen {
        ClockScreen {
            now_ms,
            local: eastern_time(now_ms),
            alarms: Vec::new(),
            timers: Vec::new(),
            offline: true,
        }
    }

    pub fn from_state_line(line: &str) -> Result<ClockScreen, String> {
        let value = json::parse(line.trim())?;
        ClockScreen::from_state_json(&value)
    }

    pub fn from_state_json(value: &Json) -> Result<ClockScreen, String> {
        let now_ms = json_i64(value.get("now"))
            .ok_or_else(|| "clock state has no now timestamp".to_string())?;
        let alarms = value
            .get("alarms")
            .and_then(Json::as_arr)
            .map(|items| items.iter().filter_map(parse_alarm).collect())
            .unwrap_or_default();
        let timers = value
            .get("timers")
            .and_then(Json::as_arr)
            .map(|items| items.iter().filter_map(parse_timer).collect())
            .unwrap_or_default();
        Ok(ClockScreen {
            now_ms,
            local: eastern_time(now_ms),
            alarms,
            timers,
            offline: false,
        })
    }

    /// Advance the displayed time, keeping the Manager's last alarm/timer data.
    pub fn set_now(&mut self, now_ms: i64) {
        self.now_ms = now_ms;
        self.local = eastern_time(now_ms);
    }

    /// Milliseconds until the screen next needs a repaint.
    pub fn next_wake_ms(&self) -> u64 {
        if let Some((remaining, _)) = self.active_timer_countdown() {
            return remaining.clamp(50, 1000);
        }
        let local_ms = self.now_ms + eastern_offset_ms(self.now_ms);
        let until_minute = 60_000 - local_ms.rem_euclid(60_000);
        until_minute.clamp(50, 60_000) as u64
    }

    /// True when a running timer has reached its end and the route should be
    /// refreshed to learn whether the server marked it done.
    pub fn timer_ended(&self) -> bool {
        self.timers
            .iter()
            .any(|timer| timer.state == "running" && timer.ends_at > 0 && timer.ends_at <= self.now_ms)
    }

    fn active_timer_countdown(&self) -> Option<(u64, &ClockTimer)> {
        let mut best: Option<(u64, &ClockTimer)> = None;
        for timer in &self.timers {
            if timer.state != "running" || timer.ends_at <= 0 {
                continue;
            }
            let remaining = (timer.ends_at - self.now_ms).max(0) as u64;
            if best.map_or(true, |(current, _)| remaining < current) {
                best = Some((remaining, timer));
            }
        }
        best
    }

    pub fn to_state(&self, width: i32, height: i32) -> UiState {
        let w = width.max(240);
        let h = height.max(180);
        let pad = (w / 20).clamp(10, 24);
        let time = format!("{:02}:{:02}", self.local.hour, self.local.minute);
        let max_by_width = ((w - pad * 2) / 29).clamp(1, 40);
        let max_by_height = ((h / 3) / 7).clamp(1, 40);
        let time_scale = max_by_width.min(max_by_height).max(2);
        let (time_w, time_h) = text_size(&time, time_scale);
        let card_h = time_h + pad * 2;
        let mut items = vec![
            UiItem::panel("bg", Rect::new(0, 0, w, h), Color::rgba(13, 17, 23, 255)),
            {
                let mut card = UiItem::panel(
                    "time_card",
                    Rect::new(pad, pad, w - pad * 2, card_h),
                    Color::rgba(22, 30, 43, 255),
                );
                card.radius = 10;
                card
            },
            UiItem::text(
                "time",
                Rect::new(
                    (w - time_w) / 2,
                    pad + (card_h - time_h) / 2,
                    time_w.max(1),
                    time_h.max(1),
                ),
                &time,
                Color::WHITE,
                time_scale,
            ),
        ];

        let date_text = format!(
            "{}, {} {}",
            weekday_name(self.local.weekday),
            month_name(self.local.month),
            self.local.day
        );
        let mut date_scale = (w / 360).clamp(1, 6);
        if text_size(&date_text, date_scale).0 > w - pad * 2 && date_scale > 1 {
            date_scale = 1;
        }
        let (date_w, date_h) = text_size(&date_text, date_scale);
        let date_y = pad + card_h + pad / 2;
        items.push(UiItem::text(
            "date",
            Rect::new((w - date_w) / 2, date_y, date_w.max(1), date_h.max(1)),
            &date_text,
            Color::rgba(160, 175, 195, 255),
            date_scale,
        ));

        let (next_text, ringing) = self.next_alarm_line();
        let mut status_scale = (w / 520).clamp(1, 4);
        if text_size(&next_text, status_scale).0 > w - pad * 2 && status_scale > 1 {
            status_scale = 1;
        }
        let (_, status_h) = text_size(&next_text, status_scale);
        let status_y = date_y + date_h + pad / 2;
        items.push(UiItem::text(
            "next",
            Rect::new(
                pad,
                status_y,
                (w - pad * 2).max(1),
                status_h.max(1),
            ),
            &next_text,
            if ringing {
                Color::rgba(240, 96, 96, 255)
            } else {
                Color::WHITE
            },
            status_scale,
        ));

        let mut y = status_y + status_h + pad / 2 + 4;
        let timer_scale = (w / 480).clamp(1, 4);
        let lines = self.timer_lines();
        if lines.is_empty() {
            items.push(UiItem::text(
                "timers",
                Rect::new(pad, y, (w - pad * 2).max(1), 10),
                "No timers",
                Color::rgba(140, 150, 165, 255),
                1,
            ));
        } else {
            for (index, line) in lines.iter().enumerate() {
                let (_, line_h) = text_size(line, timer_scale);
                if y + line_h > h - pad - 34 {
                    break;
                }
                items.push(UiItem::text(
                    &format!("timer_{index}"),
                    Rect::new(pad, y, (w - pad * 2).max(1), line_h.max(1)),
                    line,
                    Color::WHITE,
                    timer_scale,
                ));
                y += line_h + 4;
            }
        }

        if self.offline {
            items.push(UiItem::text(
                "offline",
                Rect::new(pad, h - pad - 18, (w - pad * 2).max(1), 10),
                "Manager offline - showing local clock",
                Color::rgba(220, 140, 80, 255),
                1,
            ));
        }

        let button_w = (w / 8).clamp(92, 220);
        let button_h = (h / 36).clamp(26, 64);
        let mut refresh = UiItem::button(
            "refresh",
            Rect::new(w - pad - button_w, h - pad - button_h, button_w, button_h),
            "Refresh",
            Color::rgba(35, 48, 68, 255),
            Color::WHITE,
            "clock.refresh",
        );
        refresh.radius = (button_h / 4).clamp(6, 16);
        refresh.scale = (w / 480).clamp(1, 3);
        items.push(refresh);

        UiState {
            app: "clock".into(),
            title: "Clock".into(),
            revision: 1,
            items,
        }
    }

    fn next_alarm_line(&self) -> (String, bool) {
        if let Some(alarm) = self.alarms.iter().find(|alarm| alarm.ringing) {
            let label = if alarm.label.is_empty() {
                "Alarm"
            } else {
                &alarm.label
            };
            return (
                format!(
                    "ALARM RINGING  {:02}:{:02}  {}",
                    alarm.hour, alarm.minute, label
                ),
                true,
            );
        }
        let next = self
            .alarms
            .iter()
            .filter(|alarm| alarm.enabled && alarm.next_at > self.now_ms)
            .min_by_key(|alarm| alarm.next_at);
        match next {
            Some(alarm) => {
                let label = if alarm.label.is_empty() {
                    "Alarm"
                } else {
                    &alarm.label
                };
                (
                    format!(
                        "Next alarm  {:02}:{:02}  {}  {}",
                        alarm.hour,
                        alarm.minute,
                        label,
                        countdown_ms(alarm.next_at - self.now_ms)
                    ),
                    false,
                )
            }
            None => ("No alarm set".into(), false),
        }
    }

    fn timer_lines(&self) -> Vec<String> {
        let mut lines: Vec<String> = self
            .timers
            .iter()
            .filter(|timer| timer.state == "running" && timer.ends_at > 0)
            .map(|timer| {
                let remaining = ((timer.ends_at - self.now_ms).max(0) / 1000) as i64;
                let label = if timer.label.is_empty() {
                    "Timer"
                } else {
                    &timer.label
                };
                format!("{}  {}", format_countdown(remaining), label)
            })
            .collect();
        if lines.is_empty() {
            let done = self
                .timers
                .iter()
                .filter(|timer| timer.state == "done")
                .count();
            if done > 0 {
                lines.push(format!("{done} timer(s) finished"));
            }
        }
        lines.truncate(3);
        lines
    }
}

fn parse_alarm(value: &Json) -> Option<ClockAlarm> {
    let uuid = value
        .get("uuid")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_string();
    let hour = json_i64(value.get("hour")).unwrap_or(0).clamp(0, 23) as i32;
    let minute = json_i64(value.get("minute")).unwrap_or(0).clamp(0, 59) as i32;
    let label = value
        .get("label")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_string();
    let enabled = value
        .get("enabled")
        .map(json_true)
        .unwrap_or(true);
    let next_at = json_i64(value.get("next_at")).unwrap_or(0);
    let ringing = value.get("ringing").map(json_true).unwrap_or(false);
    let snooze_until = json_i64(value.get("snooze_until")).unwrap_or(0);
    Some(ClockAlarm {
        uuid,
        hour,
        minute,
        label,
        enabled,
        next_at,
        ringing,
        snooze_until,
    })
}

fn parse_timer(value: &Json) -> Option<ClockTimer> {
    let uuid = value
        .get("uuid")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_string();
    let label = value
        .get("label")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_string();
    let ends_at = json_i64(value.get("ends_at")).unwrap_or(0);
    let state = value
        .get("state")
        .and_then(Json::as_str)
        .unwrap_or("running")
        .to_string();
    let kind = value
        .get("kind")
        .and_then(Json::as_str)
        .unwrap_or("timer")
        .to_string();
    Some(ClockTimer {
        uuid,
        label,
        ends_at,
        state,
        kind,
    })
}

fn json_i64(value: Option<&Json>) -> Option<i64> {
    match value {
        Some(Json::Int(number)) => Some(*number),
        Some(Json::Str(text)) => text.trim().parse().ok(),
        Some(Json::Bool(flag)) => Some(if *flag { 1 } else { 0 }),
        _ => None,
    }
}

fn json_true(value: &Json) -> bool {
    match value {
        Json::Bool(flag) => *flag,
        Json::Int(number) => *number != 0,
        Json::Str(text) => !matches!(text.as_str(), "" | "0" | "off" | "false"),
        _ => false,
    }
}

/// Eastern wall-clock fields for a UTC epoch value (house rule: the person
/// reads Eastern, the box and DB are UTC). US daylight saving from 2007:
/// second Sunday in March 02:00 local to first Sunday in November 02:00 local.
pub fn eastern_time(utc_ms: i64) -> LocalTime {
    let offset = eastern_offset_ms(utc_ms);
    let local_ms = utc_ms + offset;
    let secs = local_ms.div_euclid(1000);
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days);
    LocalTime {
        year,
        month,
        day,
        hour: (rem / 3600) as i32,
        minute: ((rem % 3600) / 60) as i32,
        second: (rem % 60) as i32,
        weekday: weekday_from_days(days),
    }
}

pub fn eastern_offset_ms(utc_ms: i64) -> i64 {
    let (year, _, _) = civil_from_days(utc_ms.div_euclid(86_400_000));
    let start = days_from_civil(year, 3, second_sunday(year, 3)) * 1000 * 86_400
        + 7 * 3_600_000;
    let end = days_from_civil(year, 11, first_sunday(year, 11)) * 1000 * 86_400
        + 6 * 3_600_000;
    if utc_ms >= start && utc_ms < end {
        -4 * 3_600_000
    } else {
        -5 * 3_600_000
    }
}

fn first_sunday(year: i32, month: u32) -> u32 {
    let first = days_from_civil(year, month, 1);
    let weekday = weekday_from_days(first);
    1 + (7 - weekday) as u32 % 7
}

fn second_sunday(year: i32, month: u32) -> u32 {
    first_sunday(year, month) + 7
}

fn weekday_from_days(days: i64) -> i32 {
    // 1970-01-01 was a Thursday (4 with Sunday = 0).
    ((days + 4).rem_euclid(7)) as i32
}

fn days_from_civil(year: i32, month: u32, day: u32) -> i64 {
    let year = year as i64 - if month <= 2 { 1 } else { 0 };
    let era = if year >= 0 { year } else { year - 399 } / 400;
    let yoe = year - era * 400;
    let mp = (month as i64 + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn civil_from_days(days: i64) -> (i32, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    year += if month <= 2 { 1 } else { 0 };
    (year as i32, month as u32, day as u32)
}

fn weekday_name(weekday: i32) -> &'static str {
    match weekday.rem_euclid(7) {
        0 => "Sun",
        1 => "Mon",
        2 => "Tue",
        3 => "Wed",
        4 => "Thu",
        5 => "Fri",
        _ => "Sat",
    }
}

fn month_name(month: u32) -> &'static str {
    match month {
        1 => "Jan",
        2 => "Feb",
        3 => "Mar",
        4 => "Apr",
        5 => "May",
        6 => "Jun",
        7 => "Jul",
        8 => "Aug",
        9 => "Sep",
        10 => "Oct",
        11 => "Nov",
        _ => "Dec",
    }
}

fn format_countdown(seconds: i64) -> String {
    let seconds = seconds.max(0);
    let hours = seconds / 3600;
    let minutes = (seconds % 3600) / 60;
    let secs = seconds % 60;
    if hours > 0 {
        format!("{:02}:{:02}:{:02}", hours, minutes, secs)
    } else {
        format!("{:02}:{:02}", minutes, secs)
    }
}

fn countdown_ms(ms: i64) -> String {
    let seconds = (ms.max(0) + 999) / 1000;
    if seconds >= 3600 {
        format!("in {}h {:02}m", seconds / 3600, (seconds % 3600) / 60)
    } else if seconds >= 60 {
        format!("in {}m", seconds / 60)
    } else {
        format!("in {}s", seconds)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scene::Scene;

    const SAMPLE: &str = r#"{
        "now": "1798027200000",
        "alarms": [
            {"uuid":"a1","hour":8,"minute":30,"label":"Wake","enabled":1,"next_at":1798032600000,"ringing":0,"snooze_until":0},
            {"uuid":"a2","hour":6,"minute":0,"label":"Off","enabled":0,"next_at":0,"ringing":0,"snooze_until":0}
        ],
        "timers": [
            {"uuid":"t1","label":"Tea","ends_at":1798027380000,"state":"running","kind":"timer"}
        ],
        "machines": [], "apps": [], "max": 10
    }"#;

    #[test]
    fn eastern_time_handles_dst_boundaries() {
        let before = eastern_time(1772953140000);
        assert_eq!((before.hour, before.minute), (1, 59));
        let after = eastern_time(1772953200000);
        assert_eq!((after.hour, after.minute), (3, 0));
        let before_fall = eastern_time(1793512740000);
        assert_eq!((before_fall.hour, before_fall.minute), (1, 59));
        let after_fall = eastern_time(1793512800000);
        assert_eq!((after_fall.hour, after_fall.minute), (1, 0));
        let winter = eastern_time(1768455045000);
        assert_eq!(
            (
                winter.year,
                winter.month,
                winter.day,
                winter.hour,
                winter.minute,
                winter.second,
                winter.weekday
            ),
            (2026, 1, 15, 0, 30, 45, 4)
        );
    }

    #[test]
    fn parses_the_manager_clock_state_shape() {
        let screen = ClockScreen::from_state_line(SAMPLE).unwrap();
        assert!(!screen.offline);
        assert_eq!(screen.now_ms, 1798027200000);
        assert_eq!(
            (screen.local.year, screen.local.month, screen.local.day),
            (2026, 12, 23)
        );
        assert_eq!((screen.local.hour, screen.local.minute), (7, 0));
        assert_eq!(screen.alarms.len(), 2);
        assert_eq!(screen.alarms[0].label, "Wake");
        assert!(screen.alarms[0].enabled);
        assert!(!screen.alarms[1].enabled);
        assert_eq!(screen.timers.len(), 1);
        assert_eq!(screen.timers[0].label, "Tea");
        assert_eq!(screen.timers[0].state, "running");
    }

    #[test]
    fn builds_text_shape_and_action_state() {
        let screen = ClockScreen::from_state_line(SAMPLE).unwrap();
        let state = screen.to_state(480, 320);
        assert_eq!(state.app, "clock");
        let mut scene = Scene::new();
        state.apply_to(&mut scene);
        let refresh = scene.hit_test(480 - 16 - 92 + 10, 320 - 16 - 26 + 10);
        let refresh = refresh.expect("refresh button is hittable");
        let node = scene.node(refresh).unwrap();
        assert_eq!(node.item_id.as_deref(), Some("refresh"));
        assert_eq!(node.action.as_deref(), Some("clock.refresh"));

        let mut frame = crate::pixel::FrameBuffer::new(480, 320);
        scene.paint(&mut frame);
        assert_eq!(frame.pixel(0, 0), Color::rgba(13, 17, 23, 255));
        // The time has painted inside the card.
        let mut painted = 0;
        for y in 0..200 {
            for x in 20..460 {
                if frame.pixel(x, y) == Color::WHITE {
                    painted += 1;
                }
            }
        }
        assert!(painted > 20, "the clock time painted pixels");
    }

    #[test]
    fn offline_screen_and_next_wake() {
        let mut screen = ClockScreen::at(1798027200000);
        assert!(screen.offline);
        let state = screen.to_state(320, 200);
        assert!(state.items.iter().any(|item| item.id == "offline"));
        assert_eq!(screen.next_wake_ms(), 60_000 - 0, "7:00 is on a minute boundary up to clamp");
        screen.set_now(1798027230000);
        assert_eq!(screen.next_wake_ms(), 30_000);
        screen.timers.push(ClockTimer {
            uuid: "t".into(),
            label: "Tea".into(),
            ends_at: 1798027235000,
            state: "running".into(),
            kind: "timer".into(),
        });
        assert_eq!(screen.next_wake_ms(), 1000);
        screen.set_now(1798027235000);
        assert!(screen.timer_ended());
        assert_eq!(screen.next_wake_ms(), 50);
    }

    #[test]
    fn ringing_alarm_wins_the_status_line() {
        let mut screen = ClockScreen::from_state_line(SAMPLE).unwrap();
        screen.alarms[0].ringing = true;
        let state = screen.to_state(480, 320);
        let next = state.items.iter().find(|item| item.id == "next").unwrap();
        assert!(next.text.starts_with("ALARM RINGING"));
    }

    #[test]
    fn phone_sized_screen_scales_time_and_button() {
        let screen = ClockScreen::from_state_line(SAMPLE).unwrap();
        let state = screen.to_state(1080, 2340);
        let time = state.items.iter().find(|item| item.id == "time").unwrap();
        assert!(time.scale >= 20, "the time scales up on a phone-sized surface");
        let refresh = state.items.iter().find(|item| item.id == "refresh").unwrap();
        assert!(refresh.rect.width >= 100 && refresh.rect.height >= 40);
        let mut scene = Scene::new();
        state.apply_to(&mut scene);
        let hit = scene.hit_test(refresh.rect.x + 10, refresh.rect.y + 10);
        assert_eq!(
            scene.node(hit.unwrap()).unwrap().action.as_deref(),
            Some("clock.refresh")
        );
    }

    #[test]
    fn countdown_formatting() {
        assert_eq!(countdown_ms(45_000), "in 45s");
        assert_eq!(countdown_ms(125_000), "in 2m");
        assert_eq!(countdown_ms(3_900_000), "in 1h 05m");
        assert_eq!(format_countdown(75), "01:15");
        assert_eq!(format_countdown(3_665), "01:01:05");
    }
}
