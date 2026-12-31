//! Nested-loop join execution with an arbitrary typed ON predicate.
//!
//! The executor's [`Plan::Join`](crate::Plan::Join) node is the equality-key
//! hash join. The planner lowers SQL joins with general `ON` conditions
//! (`ON a.x = b.y AND b.kind = '...'`); [`nested_loop_join`] evaluates the
//! compiled predicate over the concatenated left-then-right row, keeping the
//! hash join's row shape: left columns then right columns, unmatched LEFT
//! rows padded with NULLs. The predicate's NULL semantics are the executor's
//! three-valued evaluation, so a NULL key never matches.

use jawnql_functions::Value;

use crate::{eval_expr, eval_expr_ctx, Bindings, ExecError, Expr, JoinType, Table};

/// Nested-loop join over in-memory rows. `predicate` is evaluated against the
/// concatenated `[left..., right...]` row; only a TRUE result (not NULL or 0)
/// matches. Unmatched left rows produce one NULL-padded row for a LEFT join.
pub fn nested_loop_join(
    left_rows: &[Vec<Value>],
    right_rows: &[Vec<Value>],
    left_width: usize,
    right_width: usize,
    join_type: JoinType,
    predicate: &Expr,
) -> Result<Vec<Vec<Value>>, ExecError> {
    nested_loop_join_ctx(
        left_rows,
        right_rows,
        left_width,
        right_width,
        join_type,
        predicate,
        &[],
        &Bindings::default(),
        None,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn nested_loop_join_ctx(
    left_rows: &[Vec<Value>],
    right_rows: &[Vec<Value>],
    left_width: usize,
    right_width: usize,
    join_type: JoinType,
    predicate: &Expr,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<Vec<Vec<Value>>, ExecError> {
    let mut out = Vec::new();
    for left_row in left_rows {
        if left_row.len() != left_width {
            return Err(ExecError::RaggedTable(format!(
                "left join row has {} cells, expected {left_width}",
                left_row.len()
            )));
        }
        let mut matched = false;
        for right_row in right_rows {
            if right_row.len() != right_width {
                return Err(ExecError::RaggedTable(format!(
                    "right join row has {} cells, expected {right_width}",
                    right_row.len()
                )));
            }
            let mut joined = Vec::with_capacity(left_width + right_width);
            joined.extend(left_row.iter().cloned());
            joined.extend(right_row.iter().cloned());
            if eval_expr_ctx(predicate, &joined, tables, bindings, outer)?.truthy() == Some(true) {
                matched = true;
                out.push(joined);
            }
        }
        if !matched && join_type == JoinType::Left {
            let mut padded = Vec::with_capacity(left_width + right_width);
            padded.extend(left_row.iter().cloned());
            padded.extend(std::iter::repeat(Value::Null).take(right_width));
            out.push(padded);
        }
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

    fn left() -> Vec<Vec<Value>> {
        vec![
            vec![Value::Int(1), t("amy")],
            vec![Value::Int(2), t("bo")],
            vec![Value::Null, t("di")],
        ]
    }

    fn right() -> Vec<Vec<Value>> {
        vec![
            vec![Value::Int(1), Value::Int(50)],
            vec![Value::Int(1), Value::Int(25)],
            vec![Value::Int(3), Value::Int(9)],
        ]
    }

    // On: left.id (col 0) = right.user_id (col 2) AND right.total (col 3) >= 30
    fn predicate() -> Expr {
        Expr::Binary(
            Box::new(Expr::Binary(
                Box::new(Expr::Column(0)),
                BinOp::Eq,
                Box::new(Expr::Column(2)),
            )),
            BinOp::And,
            Box::new(Expr::Binary(
                Box::new(Expr::Column(3)),
                BinOp::Ge,
                Box::new(Expr::Literal(Value::Int(30))),
            )),
        )
    }

    #[test]
    fn inner_join_evaluates_the_on_predicate() {
        let rows = nested_loop_join(&left(), &right(), 2, 2, JoinType::Inner, &predicate()).unwrap();
        assert_eq!(rows, vec![vec![Value::Int(1), t("amy"), Value::Int(1), Value::Int(50)]]);
    }

    #[test]
    fn left_join_pads_unmatched_rows_including_null_keys() {
        let rows = nested_loop_join(&left(), &right(), 2, 2, JoinType::Left, &predicate()).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![Value::Int(1), t("amy"), Value::Int(1), Value::Int(50)],
                vec![Value::Int(2), t("bo"), Value::Null, Value::Null],
                vec![Value::Null, t("di"), Value::Null, Value::Null],
            ]
        );
    }

    #[test]
    fn ragged_inputs_are_refused() {
        let bad = vec![vec![Value::Int(1)]];
        let error = nested_loop_join(&bad, &right(), 2, 2, JoinType::Inner, &predicate()).unwrap_err();
        assert_eq!(error.code(), "EXEC_RAGGED_TABLE");
    }
}
