//! The typed route catalogue for the `jawn-web` route bridge.
//!
//! One row per declared app action in `perl/gb/app_actions_generated.pl`; the
//! table in `routes_generated.rs` is produced by
//! `scripts/engine_route_catalog.pl`. Names use the dotted `app.do` form
//! (`clock.timers`, `email.count`) and every row carries the server's own
//! method, path, kind, declared parameters and required parameters.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouteKind {
    Read,
    Write,
}

impl RouteKind {
    pub fn as_str(self) -> &'static str {
        match self {
            RouteKind::Read => "read",
            RouteKind::Write => "write",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RouteSpec {
    /// Dotted `app.do` name, e.g. `clock.timers`.
    pub name: &'static str,
    pub app: &'static str,
    pub action: &'static str,
    pub method: &'static str,
    pub path: &'static str,
    pub kind: RouteKind,
    /// Declared parameter names (the route's own app-action slots).
    pub params: &'static [&'static str],
    /// Parameters the route requires to be non-empty.
    pub required: &'static [&'static str],
    /// Human confirmation line for a write action, when declared.
    pub confirm: Option<&'static str>,
}

mod generated {
    use super::{RouteKind, RouteSpec};
    include!("routes_generated.rs");
}

pub use generated::ROUTES;

/// Find a route by its dotted `app.do` name.
pub fn find(name: &str) -> Option<&'static RouteSpec> {
    ROUTES.iter().find(|route| route.name == name)
}

/// Find a route by method and path (the declared Manager route itself).
pub fn find_by_path(method: &str, path: &str) -> Option<&'static RouteSpec> {
    ROUTES
        .iter()
        .find(|route| route.method.eq_ignore_ascii_case(method) && route.path == path)
}

/// The number of typed routes in the catalogue.
pub fn len() -> usize {
    ROUTES.len()
}
