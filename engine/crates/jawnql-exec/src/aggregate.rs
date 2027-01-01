//! Expression-based group-by and aggregate execution (GROUP BY / HAVING).
//!
//! [`Plan::AggregateRows`](crate::Plan::AggregateRows) evaluates typed group
//! expressions and aggregate argument expressions per input row, groups by the
//! evaluated key (numeric-unifying `1` == `1.0`, NULLs grouped together,
//! key-sorted group output order matching SQLite) and feeds each group's argument values to
//! [`jawnql_functions::eval_aggregate`]. HAVING lowers to a Filter over the
//! aggregate output layout `[group values..., aggregate values...]`.

use jawnql_functions::{eval_aggregate, Value};

use crate::{
    cmp_key_slices, eval_expr, eval_expr_ctx, join_key, AggArg, Bindings, ExecError, Expr, Table,
};

/// Run a group-by aggregate plan node over in-memory rows.
pub fn aggregate_rows(
    rows: &[Vec<Value>],
    group_by: &[Expr],
    aggregates: &[AggArg],
) -> Result<Vec<Vec<Value>>, ExecError> {
    aggregate_rows_ctx(rows, group_by, aggregates, &[], &Bindings::default(), None)
}

pub fn aggregate_rows_ctx(
    rows: &[Vec<Value>],
    group_by: &[Expr],
    aggregates: &[AggArg],
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<Vec<Vec<Value>>, ExecError> {
    // (group key values, member row indexes); sorted by group key below.
    let mut groups: Vec<(Vec<Value>, Vec<usize>)> = Vec::new();
    // Encoded-key index: O(1) per row instead of re-encoding every group.
    let mut group_index: std::collections::HashMap<Vec<String>, usize> =
        std::collections::HashMap::new();
    for (row_idx, row) in rows.iter().enumerate() {
        let mut key = Vec::with_capacity(group_by.len());
        for expr in group_by {
            key.push(eval_expr_ctx(expr, row, tables, bindings, outer)?);
        }
        let encoded: Vec<String> = key.iter().map(join_key).collect();
        if let Some(&pos) = group_index.get(&encoded) {
            groups[pos].1.push(row_idx);
        } else {
            let pos = groups.len();
            groups.push((key, vec![row_idx]));
            group_index.insert(encoded, pos);
        }
    }
    if group_by.is_empty() && groups.is_empty() {
        groups.push((Vec::new(), Vec::new()));
    }
    // SQLite returns GROUP BY groups sorted by the group key (its grouping
    // b-tree), even with no ORDER BY; match that so LIMIT subsets and the
    // scorecard's canonical hash agree.
    groups.sort_by(|a, b| cmp_key_slices(&a.0, &b.0));
    let mut out = Vec::with_capacity(groups.len());
    for (key, members) in groups {
        let mut out_row = key;
        for spec in aggregates {
            let value = match &spec.arg {
                None => Value::Int(members.len() as i64),
                Some(arg) => {
                    let mut values = Vec::with_capacity(members.len());
                    for &idx in &members {
                        values.push(eval_expr_ctx(arg, &rows[idx], tables, bindings, outer)?);
                    }
                    eval_aggregate(&spec.func, &values).map_err(ExecError::Function)?
                }
            };
            out_row.push(value);
        }
        out.push(out_row);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::BinOp;

    fn t(text: &str) -> Value {
        Value::Text(text.to_string())
    }

    fn users() -> Vec<Vec<Value>> {
        vec![
            vec![Value::Int(1), t("amy"), Value::Int(34), t("lyon")],
            vec![Value::Int(2), t("bo"), Value::Int(17), t("lyon")],
            vec![Value::Int(3), t("cy"), Value::Int(52), t("oslo")],
            vec![Value::Int(4), t("di"), Value::Null, t("oslo")],
        ]
    }

    #[test]
    fn group_concat_members_follow_scan_order_within_sorted_groups() {
        // SQLite accumulates group_concat in scan order; the executor scans
        // rows in row order and keeps that order inside each key-sorted group
        // (job 00001198). On the sampled house query SQLite 3.46.1 scans index
        // idx11_appts (app, server_time, status) instead, so its member order
        // follows that index; the allowance is recorded in the scorecard.
        let rows = vec![
            vec![Value::Int(10), t("a"), Value::Int(3)],
            vec![Value::Int(20), t("a"), Value::Int(3)],
            vec![Value::Int(3), t("a"), Value::Int(1)],
            vec![Value::Int(11), t("a"), Value::Int(3)],
            vec![Value::Int(21), t("b"), Value::Int(2)],
        ];
        let out = aggregate_rows(
            &rows,
            &vec![Expr::Column(1), Expr::Column(2)],
            &vec![
                AggArg { func: "count".to_string(), arg: None },
                AggArg { func: "group_concat".to_string(), arg: Some(Expr::Column(0)) },
            ],
        )
        .unwrap();
        assert_eq!(
            out,
            vec![
                vec![t("a"), Value::Int(1), Value::Int(1), t("3")],
                vec![t("a"), Value::Int(3), Value::Int(3), t("10,20,11")],
                vec![t("b"), Value::Int(2), Value::Int(1), t("21")],
            ],
            "groups are key-sorted and group_concat keeps scan order within a group"
        );
    }

    #[test]
    fn group_by_expression_and_typed_aggregate_arguments() {
        let plan_group = vec![Expr::Column(3)];
        let specs = vec![
            AggArg { func: "count".to_string(), arg: None },
            AggArg { func: "sum".to_string(), arg: Some(Expr::Column(2)) },
            AggArg { func: "avg".to_string(), arg: Some(Expr::Column(2)) },
            AggArg { func: "min".to_string(), arg: Some(Expr::Column(2)) },
            AggArg { func: "max".to_string(), arg: Some(Expr::Column(2)) },
        ];
        let rows = aggregate_rows(&users(), &plan_group, &specs).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![t("lyon"), Value::Int(2), Value::Int(51), Value::Real(25.5), Value::Int(17), Value::Int(34)],
                vec![t("oslo"), Value::Int(2), Value::Int(52), Value::Real(52.0), Value::Int(52), Value::Int(52)],
            ]
        );
    }

    #[test]
    fn count_star_counts_rows_and_expressions_evaluate_per_row() {
        // count(age + 1) skips the NULL age row; sum(coalesce-like arg) uses the expression.
        let specs = vec![
            AggArg { func: "count".to_string(), arg: None },
            AggArg {
                func: "count".to_string(),
                arg: Some(Expr::Binary(
                    Box::new(Expr::Column(2)),
                    BinOp::Add,
                    Box::new(Expr::Literal(Value::Int(1))),
                )),
            },
        ];
        let rows = aggregate_rows(&users(), &[], &specs).unwrap();
        assert_eq!(rows, vec![vec![Value::Int(4), Value::Int(3)]]);
    }

    #[test]
    fn empty_input_yields_one_empty_group_row() {
        let specs = vec![
            AggArg { func: "count".to_string(), arg: None },
            AggArg { func: "sum".to_string(), arg: Some(Expr::Column(2)) },
        ];
        let rows = aggregate_rows(&[], &[], &specs).unwrap();
        assert_eq!(rows, vec![vec![Value::Int(0), Value::Null]]);
        // With a GROUP BY there are no groups at all.
        assert!(aggregate_rows(&[], &[Expr::Column(3)], &specs).unwrap().is_empty());
    }

    #[test]
    fn group_by_without_order_by_is_key_sorted_like_sqlite() {
        let rows = vec![
            vec![t("zeta"), Value::Int(1)],
            vec![t("alpha"), Value::Int(2)],
            vec![t("zeta"), Value::Int(3)],
            vec![Value::Null, Value::Int(4)],
        ];
        let specs = vec![AggArg { func: "sum".to_string(), arg: Some(Expr::Column(1)) }];
        let out = aggregate_rows(&rows, &[Expr::Column(0)], &specs).unwrap();
        assert_eq!(
            out,
            vec![
                vec![Value::Null, Value::Int(4)],
                vec![t("alpha"), Value::Int(2)],
                vec![t("zeta"), Value::Int(4)],
            ],
            "GROUP BY returns key-sorted groups (NULL first) with no ORDER BY"
        );
    }

    #[test]
    fn many_groups_use_a_hash_index_and_keep_key_sorted_order() {
        // 20,000 rows across 5,000 groups: the old linear group scan
        // re-encoded every existing group key per row (O(rows x groups)); the
        // hash index keeps this well under the bound even in a debug build.
        let rows: Vec<Vec<Value>> = (0..20_000i64)
            .map(|i| vec![Value::Int(i % 5_000), Value::Int(1)])
            .collect();
        let specs = vec![AggArg {
            func: "sum".to_string(),
            arg: Some(Expr::Column(1)),
        }];
        let start = std::time::Instant::now();
        let out = aggregate_rows(&rows, &[Expr::Column(0)], &specs).unwrap();
        let elapsed = start.elapsed();
        assert_eq!(out.len(), 5_000, "one group per distinct key");
        assert_eq!(
            out.first().unwrap(),
            &vec![Value::Int(0), Value::Int(4)],
            "key-sorted order with four rows per key"
        );
        assert_eq!(out.last().unwrap(), &vec![Value::Int(4_999), Value::Int(4)]);
        assert!(
            elapsed < std::time::Duration::from_secs(5),
            "hash-indexed grouping should be fast, took {:?}",
            elapsed
        );
    }
}
