//! Lowering native jawncode reads to the query IR (slice 13, job 00000786;
//! docs/jawnql.md decision 24). A read-capability lookup (the Guide/voice
//! one-call over the native capability index) is an FTS search over
//! `jawncode_index` with optional app/surface filters, projected to the
//! capability name and compiled `ir`; this lowers that shape to the landed
//! query-core plan types (`jawnql_planner::Plan`) without editing the query
//! crates.

use jawnql_jawncode::INDEX_COLLECTION;
use jawnql_planner::{Expr, Plan, SearchKind};
use jawnql_types::Value;

/// Lower a read-capability lookup into the query IR: an FTS search over the
/// native `jawncode_index` collection, optionally filtered by the owning `app`
/// and/or an offered `surface`, projected to the capability `name` and
/// compiled `ir`, and limited to `limit` rows (at least 1).
pub fn lower_capability_read(
    query: &str,
    surface: Option<&str>,
    app: Option<&str>,
    limit: u64,
) -> Plan {
    let mut plan = Plan::Search {
        input: Box::new(Plan::scan(INDEX_COLLECTION)),
        kind: SearchKind::Fts,
        query: query.to_string(),
    };
    if let Some(app) = app {
        plan = plan.filter(Expr::eq(
            Expr::col("app"),
            Expr::lit(Value::Text(app.to_string())),
        ));
    }
    if let Some(surface) = surface {
        plan = plan.filter(Expr::eq(
            Expr::col("surfaces"),
            Expr::lit(Value::Text(surface.to_string())),
        ));
    }
    plan.project(vec![Expr::col("name"), Expr::col("ir")])
        .limit(limit.max(1))
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_planner::BinOp;

    #[test]
    fn read_capability_lowers_to_an_fts_search_over_the_index() {
        let plan = lower_capability_read("count threads", None, None, 5);
        let Plan::Limit { input, limit, offset } = &plan else {
            panic!("expected a limit, got {plan:?}");
        };
        assert_eq!(*limit, 5);
        assert_eq!(*offset, 0);
        let Plan::Project { input, columns } = input.as_ref() else {
            panic!("expected a project, got {input:?}");
        };
        assert_eq!(columns.len(), 2);
        let Plan::Search { input, kind, query } = input.as_ref() else {
            panic!("expected a search, got {input:?}");
        };
        assert_eq!(*kind, SearchKind::Fts);
        assert_eq!(query, "count threads");
        let Plan::Scan { table, columns } = input.as_ref() else {
            panic!("expected a scan, got {input:?}");
        };
        assert_eq!(table, "jawncode_index");
        assert!(columns.is_empty());
    }

    #[test]
    fn app_and_surface_become_filter_predicates_and_limit_is_at_least_one() {
        let plan = lower_capability_read("threads", Some("voice"), Some("mailbox"), 0);
        // Walk the plan: Limit -> Project -> Filter(surface) -> Filter(app) -> Search.
        let Plan::Limit { input, limit, .. } = &plan else {
            panic!("expected a limit");
        };
        assert_eq!(*limit, 1);
        let Plan::Project { input, .. } = input.as_ref() else {
            panic!("expected a project");
        };
        let Plan::Filter { input, predicate } = input.as_ref() else {
            panic!("expected a surface filter");
        };
        assert_eq!(
            predicate,
            &Expr::Binary {
                op: BinOp::Eq,
                left: Box::new(Expr::Column("surfaces".to_string())),
                right: Box::new(Expr::Literal(Value::Text("voice".to_string()))),
            }
        );
        let Plan::Filter { input, predicate } = input.as_ref() else {
            panic!("expected an app filter");
        };
        assert_eq!(
            predicate,
            &Expr::Binary {
                op: BinOp::Eq,
                left: Box::new(Expr::Column("app".to_string())),
                right: Box::new(Expr::Literal(Value::Text("mailbox".to_string()))),
            }
        );
        assert!(matches!(input.as_ref(), Plan::Search { .. }));
    }
}
