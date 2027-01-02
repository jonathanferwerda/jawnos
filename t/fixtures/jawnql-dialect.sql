-- jawnql differential dialect fixture.
--
-- Every construct the SQL corpus (t/fixtures/jawnql-sql-corpus.json) finds in
-- the house is exercised here against SQLite so scripts/jawnql_differential.pl
-- can record canonical result types/values and compare a future jawnql engine
-- against the same cases.
--
-- Directives (only when a statement is not already open):
--   -- @case NAME      the next statement is a result case
--   -- @error NAME     the next statement must fail
--   -- @feature a,b    dialect features the next statement exercises
--   -- @note TEXT      free commentary
--   -- @allow a,b      accepted result difference the next case records
--                      (order_unspecified, order_ties, group_concat_order)
--
-- Statements without a @case/@error marker are setup. All text is ASCII and
-- deterministic; the oracle pins TZ=UTC before running.

-- ---- schema shape: DDL surface -------------------------------------------
-- @feature ddl,primary_key,autoincrement,not_null,unique_constraint,default_value
CREATE TABLE probe (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  grp TEXT DEFAULT 'none',
  score INTEGER,
  note TEXT UNIQUE,
  tag TEXT
);

-- @feature insert
INSERT INTO probe (name, grp, score, note, tag) VALUES
  ('alpha', 'a', 10, 'n1', 'x'),
  ('Beta', 'a', 20, 'n2', 'y'),
  ('gamma', 'b', 30, 'n3', 'x'),
  ('delta', 'b', NULL, 'n4', NULL);

-- @feature update
UPDATE probe SET score = 15 WHERE name = 'alpha';

-- @feature insert_select
INSERT INTO probe (name, grp, score, note) SELECT 'extra', 'c', 40, 'n5';

-- @feature ddl
CREATE INDEX probe_grp_score ON probe (grp, score);

-- @feature expression_index,ddl
CREATE INDEX probe_lower_name ON probe (lower(name));

-- @feature partial_index,ddl
CREATE INDEX probe_high_score ON probe (score) WHERE score > 100;

-- @feature view,ddl
CREATE VIEW probe_view AS SELECT name, score FROM probe WHERE score IS NOT NULL;

CREATE TABLE probe_log (id INTEGER PRIMARY KEY, name TEXT);

-- @feature trigger,ddl
CREATE TRIGGER probe_ai AFTER INSERT ON probe BEGIN INSERT INTO probe_log (name) VALUES (new.name); END;

CREATE TABLE probe_copy (id INTEGER PRIMARY KEY, name TEXT);
INSERT INTO probe_copy (id, name) VALUES (1, 'one'), (2, 'two');

-- @feature alter_add_column
ALTER TABLE probe_copy ADD COLUMN extra TEXT;

CREATE TABLE probe_old (id INTEGER PRIMARY KEY, name TEXT);
-- @feature alter_rename
ALTER TABLE probe_old RENAME TO probe_renamed;

CREATE TABLE probe_drop (id INTEGER PRIMARY KEY, name TEXT, junk TEXT);
-- @feature alter_drop_column
ALTER TABLE probe_drop DROP COLUMN junk;

-- @feature without_rowid,ddl
CREATE TABLE probe_wr (k TEXT PRIMARY KEY, v TEXT) WITHOUT ROWID;
INSERT INTO probe_wr (k, v) VALUES ('k1', 'v1'), ('k2', 'v2');

-- ---- FTS5 ------------------------------------------------------------------
-- @feature fts5_ddl,virtual_table
CREATE VIRTUAL TABLE probe_fts USING fts5(body);
INSERT INTO probe_fts (body) VALUES ('the quick brown fox'), ('lazy dog sleeps');
-- @feature fts_auxiliary,virtual_table
CREATE VIRTUAL TABLE probe_fts_vocab USING fts5vocab(probe_fts, 'row');
-- @feature fts_optimize
INSERT INTO probe_fts (probe_fts) VALUES ('optimize');

-- ---- JSON / JSON1 ---------------------------------------------------------
CREATE TABLE probe_doc (id INTEGER PRIMARY KEY, doc TEXT);
INSERT INTO probe_doc (id, doc) VALUES
  (1, '{"a": {"b": [1, 2, 3]}, "k": "v", "flag": true}'),
  (2, '{"a": {"b": [4]}, "k": "w"}');

CREATE TABLE probe_doc_bin (id INTEGER PRIMARY KEY, doc BLOB);
INSERT INTO probe_doc_bin (id, doc) SELECT id, jsonb(doc) FROM probe_doc;

-- ---- transaction and savepoint --------------------------------------------
-- @feature transaction,savepoint
BEGIN;
UPDATE probe SET score = 16 WHERE id = 1;
SAVEPOINT sp1;
UPDATE probe SET score = 99 WHERE id = 1;
ROLLBACK TO sp1;
RELEASE sp1;
COMMIT;

-- ---- ATTACH and maintenance -----------------------------------------------
-- @feature attach
ATTACH ':memory:' AS aux;
CREATE TABLE aux.t (x);
INSERT INTO aux.t VALUES (7);

-- @feature vacuum
VACUUM;

-- @feature analyze
ANALYZE;

-- @feature reindex
REINDEX;

-- @feature pragma,pragma_maintenance
PRAGMA busy_timeout = 15000;

-- ---- delete and delete-limit setup -----------------------------------------
CREATE TABLE probe_del (id INTEGER PRIMARY KEY, score INTEGER);
INSERT INTO probe_del (id, score) VALUES (1, 10), (2, 20), (3, 30);
-- @feature delete,delete_limit
DELETE FROM probe_del WHERE score > 0 LIMIT 1;

-- ---- update-from setup -----------------------------------------------------
-- @feature update_from
UPDATE probe_copy SET name = p.name FROM probe p WHERE p.id = probe_copy.id;

-- ---- cases -----------------------------------------------------------------

-- @case select_order_limit
-- @feature select,order_by,limit,offset
SELECT name FROM probe ORDER BY id LIMIT 3 OFFSET 1;

-- @case nulls_ordering
-- @feature nulls_ordering,order_by
SELECT name, score FROM probe ORDER BY score ASC NULLS LAST, id;

-- @case types_affinity
-- @feature ddl,primary_key,autoincrement,not_null,unique_constraint,default_value,select
SELECT id, typeof(id), grp, typeof(grp), score, typeof(score), note FROM probe WHERE id = 1;

-- @case cast_affinity
-- @feature cast
SELECT CAST('42' AS INTEGER) AS i, CAST('3.50' AS REAL) AS r, CAST(7 AS TEXT) AS t,
       typeof(CAST('42' AS INTEGER)) AS ti, typeof(CAST('3.5' AS REAL)) AS tr;

-- @case aggregate_group
-- @feature aggregate,group_by,having,group_concat
SELECT grp, count(*) AS n, sum(score) AS s, avg(score) AS a, min(score) AS mn, max(score) AS mx,
       group_concat(name, '|') AS names
FROM probe GROUP BY grp HAVING count(*) > 0 ORDER BY grp;

-- @case distinct_case
-- @feature distinct,case
SELECT DISTINCT CASE WHEN score IS NULL THEN 'none' WHEN score >= 30 THEN 'high' ELSE 'low' END AS band
FROM probe ORDER BY band;

-- @case coalesce_nullif
-- @feature coalesce_nullif
SELECT coalesce(score, -1) AS c, ifnull(tag, '?') AS i, nullif(grp, 'a') AS n,
       iif(score > 15, 'y', 'n') AS f
FROM probe ORDER BY id;

-- @case math_string
-- @feature math_function,string_function,substr
SELECT abs(-5) AS ab, round(3.14159, 2) AS ro, length('hello') AS le, upper('abc') AS up,
       lower('ABC') AS lo, substr('abcdef', 2, 3) AS su, replace('a-b-c', '-', '_') AS re,
       trim('  x  ') AS tr, instr('hello', 'll') AS ins, hex('AB') AS he, quote('a''b') AS qu,
       printf('%04d', 7) AS pr, char(65) AS ch, unicode('A') AS uni;

-- @case like_match
-- @feature like
SELECT name FROM probe WHERE name LIKE 'a%' OR name LIKE 'B%' ORDER BY name;

-- @case like_escape
-- @feature like,like_escape
SELECT 'a%b' LIKE 'a!%b' ESCAPE '!' AS m, 'axb' LIKE 'a!%b' ESCAPE '!' AS n;

-- @case in_between
-- @feature in_list,between
SELECT name FROM probe WHERE id IN (1, 3) AND score BETWEEN 5 AND 25 ORDER BY name;

-- @case subquery_exists
-- @feature subquery,exists_clause
SELECT name FROM probe p
WHERE EXISTS (SELECT 1 FROM probe q WHERE q.grp = p.grp AND q.score > p.score)
ORDER BY name;

-- @case join_union
-- @feature join,union,view
SELECT p.name AS name, v.score AS score FROM probe p LEFT JOIN probe_view v ON v.name = p.name
WHERE p.id <= 2
UNION ALL
SELECT 'z' AS name, 0 AS score
ORDER BY name, score;

-- @case view_query
-- @feature view
SELECT name, score FROM probe_view ORDER BY name;

-- @case cte_query
-- @feature cte
WITH totals AS (SELECT grp, count(*) AS n FROM probe GROUP BY grp)
SELECT grp, n FROM totals ORDER BY grp;

-- @case cte_recursive_query
-- @feature cte_recursive,union
WITH RECURSIVE nums(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM nums WHERE x < 4)
SELECT sum(x) AS total FROM nums;

-- @case json_extract_query
-- @feature json1,json_path
SELECT id, json_extract(doc, '$.a.b[0]') AS first, json_extract(doc, '$.k') AS k,
       json_valid(doc) AS ok, json_type(doc, '$.flag') AS flagtype
FROM probe_doc ORDER BY id;

-- @case json_operator_query
-- @feature json_operator,json1,json_path
SELECT id, doc ->> '$.k' AS k, doc -> '$.a' AS a FROM probe_doc ORDER BY id;

-- @case json_each_query
-- @feature json1,json_path
SELECT d.id AS id, e.key AS key, e.value AS value, e.type AS type
FROM probe_doc d, json_each(d.doc, '$.a.b') e
ORDER BY d.id, e.key;

-- @case json_construct_query
-- @feature json1
SELECT json_object('a', 1, 'b', json_array(1, 2)) AS obj,
       json_array_length('[1,2,3]') AS len,
       json_set('{"a":1}', '$.a', 2) AS s,
       json_group_array(name) AS names
FROM probe WHERE grp = 'a';

-- @case json_mutation_query
-- @feature json1,json_path
SELECT json_set('{"a":1,"b":2}', '$.a', 9, '$.c', 3) AS doc_set,
       json_insert('{"a":1}', '$.a', 9, '$.b', 2) AS doc_insert,
       json_replace('{"a":1}', '$.a', 9, '$.b', 2) AS doc_replace,
       json_remove('{"a":1,"b":2}', '$.a') AS doc_remove,
       json_set('[1,2,3]', '$[1]', 20, '$[#]', 4) AS arr_set;

-- @case json_patch_query
-- @feature json1
SELECT json_patch('{"a":1,"b":2}', '{"b":3,"c":4}') AS patched,
       json_patch('{"a":1}', '{"a":null}') AS removed,
       json_quote('a"b') AS quoted;

-- @case json_valid_query
-- @feature json1
SELECT json_valid('{"a":1}') AS ok_obj, json_valid('[1,2]') AS ok_arr,
       json_valid('{"a":') AS bad_missing, json_valid('not json') AS bad_text,
       json_valid('{"a":1} trailing') AS bad_trailing, json_valid('') AS empty,
       json_valid(NULL) AS null_arg, json_valid(' {"a":1} ') AS ws;

-- @case json_nested_quoted_query
-- @feature json1,json_path,json_operator
SELECT json_extract('{"a.b": {"c d": [10, {"e": "x"}]}}', '$."a.b"."c d"[1].e') AS nested,
       '{"a.b": {"c d": [10, 20]}}' -> '$."a.b"."c d"[1]' AS arrow,
       '{"a.b": {"c d": [10, 20]}}' ->> '$."a.b"."c d"[1]' AS arrow_text,
       typeof('{"a.b": {"c d": [10, 20]}}' -> '$."a.b"."c d"[1]') AS arrow_type,
       typeof('{"a.b": {"c d": [10, 20]}}' ->> '$."a.b"."c d"[1]') AS arrow_text_type;

-- @case json_type_length_query
-- @feature json1,json_path
SELECT json_array_length('[1,2,3]') AS array_len,
       json_array_length('{"a":[1,2]}', '$.a') AS path_len,
       json_array_length('{"a":1}', '$.z') AS missing_len,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.a') AS t_null,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.b') AS t_true,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.c') AS t_false,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.d') AS t_int,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.e') AS t_real,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.f') AS t_text,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.g') AS t_array,
       json_type('{"a":null,"b":true,"c":false,"d":1,"e":1.5,"f":"s","g":[],"h":{}}', '$.h') AS t_object,
       json_type('{"a":1}', '$.z') AS t_missing,
       json_type('[1]') AS t_root_array;

-- @case json_group_query
-- @feature json1
SELECT json_group_array(name ORDER BY id) AS names,
       json_group_object(name, score ORDER BY id) AS pairs,
       json_group_array(tag ORDER BY id) AS tags
FROM (SELECT 1 AS id, 'a' AS name, 10 AS score, NULL AS tag
      UNION ALL SELECT 2, 'b', 20, 'x');

-- @case json_doc_parity_query
-- @feature json1,json_path,json_operator
SELECT t.id AS id,
       json_extract(t.doc, '$.a.b[0]') = json_extract(b.doc, '$.a.b[0]') AS same_extract,
       json_type(t.doc, '$.a.b') = json_type(b.doc, '$.a.b') AS same_type,
       json_array_length(t.doc, '$.a.b') = json_array_length(b.doc, '$.a.b') AS same_length,
       (t.doc ->> '$.k') = (b.doc ->> '$.k') AS same_operator,
       typeof(t.doc) AS text_type, typeof(b.doc) AS binary_type
FROM probe_doc t JOIN probe_doc_bin b ON b.id = t.id ORDER BY t.id;

-- @case upsert_returning
-- @feature upsert,returning
INSERT INTO probe_copy (id, name) VALUES (1, 'one-updated')
ON CONFLICT(id) DO UPDATE SET name = excluded.name
RETURNING id, name;

-- @case upsert_state
-- @feature upsert
SELECT id, name FROM probe_copy ORDER BY id;

-- @case values_list
-- @feature values_standalone
VALUES (1, 'a'), (2, 'b');

-- @case rowid_query
-- @feature rowid,primary_key
SELECT rowid, id, name FROM probe ORDER BY rowid LIMIT 2;

-- @case sqlite_master_query
-- @feature sqlite_master,ddl
SELECT type, count(*) AS n FROM sqlite_master WHERE name LIKE 'probe%' GROUP BY type ORDER BY type;

-- @case pragma_table_info_query
-- @feature pragma_table_info,ddl
SELECT cid, name, type, "notnull", pk FROM pragma_table_info('probe') ORDER BY cid;

-- @case pragma_query
-- @feature pragma
PRAGMA busy_timeout;

-- @case explain_query
-- @feature explain
EXPLAIN QUERY PLAN SELECT id FROM probe WHERE grp = 'a' ORDER BY score;

-- @case fts_match_query
-- @feature fts_match,fts5_ddl,virtual_table
SELECT body FROM probe_fts WHERE probe_fts MATCH 'quick' ORDER BY rowid;

-- @case fts_bm25_query
-- @feature fts_bm25,fts_match
SELECT body, round(bm25(probe_fts), 6) AS rank
FROM probe_fts WHERE probe_fts MATCH 'lazy OR quick' ORDER BY rank, rowid;

-- @case fts_snippet_query
-- @feature fts_match,string_function
SELECT snippet(probe_fts, 0, '[', ']', '...', 5) AS snip FROM probe_fts WHERE probe_fts MATCH 'dog';

-- @case fts_vocab_query
-- @feature fts_auxiliary,virtual_table
SELECT term, doc, cnt FROM probe_fts_vocab ORDER BY term;

-- @case fts_count_query
-- @feature fts_optimize,fts5_ddl
SELECT count(*) AS n FROM probe_fts;

-- @case date_functions_query
-- @feature date_function
SELECT date('2026-01-02T03:04:05Z') AS d, time('2026-01-02 03:04:05') AS t,
       datetime('2026-01-02', '+1 day') AS dt, julianday('2026-01-02') AS jd,
       strftime('%Y-%m-%d %H:%M', '2026-01-02 03:04:05') AS sf,
       unixepoch('2026-01-02T00:00:00Z') AS ue;

-- @case date_localtime_query
-- @feature date_localtime,date_function
SELECT date('2026-01-02 03:04:05', 'utc') AS u, datetime('2026-01-02 03:04:05', 'localtime') AS l;

-- @case transaction_state
-- @feature transaction,savepoint
SELECT score FROM probe WHERE id = 1;

-- @case attach_query
-- @feature attach
SELECT x FROM aux.t;

-- @case alter_add_column_query
-- @feature alter_add_column,pragma_table_info
SELECT name, type FROM pragma_table_info('probe_copy') ORDER BY cid;

-- @case alter_rename_query
-- @feature alter_rename,sqlite_master
SELECT name FROM sqlite_master WHERE name = 'probe_renamed';

-- @case alter_drop_column_query
-- @feature alter_drop_column,pragma_table_info
SELECT name FROM pragma_table_info('probe_drop') ORDER BY cid;

-- @feature trigger,insert
INSERT INTO probe (name, grp, score, note) VALUES ('triggered', 'c', 50, 'n6');

-- @case trigger_query
-- @feature trigger
SELECT name FROM probe_log ORDER BY id;

-- @case update_from_state
-- @feature update_from
SELECT id, name FROM probe_copy ORDER BY id;

-- @case delete_limit_state
-- @feature delete,delete_limit
SELECT id, score FROM probe_del ORDER BY id;

-- @case without_rowid_query
-- @feature without_rowid
SELECT k, v FROM probe_wr ORDER BY k;

-- @case ddl_columns_after_alter
-- @feature ddl,alter_add_column
SELECT count(*) AS n FROM pragma_table_info('probe_copy');

-- @case integrity_check_ok
-- @feature integrity_check
PRAGMA integrity_check;

-- @error not_null_violation
-- @feature not_null
INSERT INTO probe (name, grp, score, note) VALUES (NULL, 'e', 1, 'n7');

-- @error json_malformed_extract
-- @feature json1,json_path
SELECT json_extract('{"a":', '$.a');

-- @error json_malformed_set
-- @feature json1,json_path
SELECT json_set('{bad}', '$.a', 1);

-- @error json_bad_path
-- @feature json1,json_path
SELECT json_extract('{"a":1}', 'bad');

-- @error unique_violation
-- @feature unique_constraint
INSERT INTO probe (name, grp, score, note) VALUES ('dup', 'e', 1, 'n1');

-- ---- round-2/round-3 sampled shapes (job 00001270) -------------------------
--
-- Shapes fixed in the round-2/round-3 sampled benchmark re-run: a mixed
-- wildcard result column, ORDER BY an expression with LIMIT, TEXT-affinity
-- literal coercion, compensated float SUM, group_concat member order (with its
-- accepted allowance), non-UTF-8 TEXT bytes round-trip, and correlated
-- NOT EXISTS / IN subqueries over a second table. Every case runs after the
-- setup above, so probe holds all six rows.

CREATE TABLE probe_rank (id INTEGER PRIMARY KEY, name TEXT, a VARCHAR(32));
-- @feature insert
INSERT INTO probe_rank (id, name, a) VALUES (1, 'one', '2'), (2, 'two', '10'), (3, 'three', '9'), (4, 'four', 'x'), (5, 'five', '');

CREATE TABLE probe_affinity (id INTEGER PRIMARY KEY, text_col VARCHAR(64));
-- @feature insert
INSERT INTO probe_affinity (id, text_col) VALUES (1, '0'), (2, '-1'), (3, '1'), (4, 'abc'), (5, ''), (6, '10');

CREATE TABLE probe_floats (id INTEGER PRIMARY KEY, x REAL);
-- @feature insert
INSERT INTO probe_floats (id, x) VALUES (1, 0.1), (2, 0.2), (3, 0.3);

CREATE TABLE probe_floats_cancel (id INTEGER PRIMARY KEY, x REAL);
-- @feature insert
INSERT INTO probe_floats_cancel (id, x) VALUES (1, 1e100), (2, 1.0), (3, -1e100);

CREATE TABLE probe_bytes (id INTEGER PRIMARY KEY, b TEXT, agent TEXT);
-- @feature insert
INSERT INTO probe_bytes (id, b, agent) VALUES (1, CAST(X'41FF42' AS TEXT), CAST(X'41FF42' AS TEXT)), (2, CAST(X'80' AS TEXT), CAST(X'80' AS TEXT)), (3, 'plain', 'plain');

CREATE TABLE probe_outer (id INTEGER PRIMARY KEY, k TEXT, v INTEGER);
-- @feature insert
INSERT INTO probe_outer (id, k, v) VALUES (1, 'a', 10), (2, 'b', 20), (3, 'c', 30), (4, 'd', 40);

CREATE TABLE probe_inner (id INTEGER PRIMARY KEY, k TEXT, n INTEGER);
-- @feature insert
INSERT INTO probe_inner (id, k, n) VALUES (1, 'a', 1), (2, 'a', 25), (3, 'b', 5), (4, 'c', NULL);

-- @case mixed_wildcard_rowid
-- @allow order_unspecified
-- @feature select,rowid
SELECT rowid AS _rowid, * FROM probe;

-- @case order_by_cast_limit
-- @feature select,order_by,cast,limit
SELECT name FROM probe_rank ORDER BY CAST(a AS INTEGER) DESC LIMIT 1;

-- @case text_affinity_literal_le
-- @feature select,cast
SELECT id, text_col FROM probe_affinity WHERE text_col <= 0 ORDER BY id;

-- @case text_affinity_literal_eq
-- @feature select
SELECT id, text_col FROM probe_affinity WHERE text_col = 0 ORDER BY id;

-- @case float_sum_compensated
-- @feature select,aggregate
SELECT sum(x) AS s, total(x) AS t, avg(x) AS a FROM probe_floats;

-- @case float_sum_cancel
-- @feature select,aggregate
SELECT sum(x) AS s, total(x) AS t FROM probe_floats_cancel;

-- @case group_concat_rowid_order
-- @allow group_concat_order
-- @feature select,aggregate,group_by,group_concat,order_by,rowid
-- SQLite reads the covering index probe_grp_score, so the member order inside a
-- group follows the index (rowid 4 before 3 in group b); jawnql's rowid scan is
-- an equally valid order, hence the group_concat_order allowance (00001198).
SELECT grp, group_concat(rowid) AS ids FROM probe GROUP BY grp ORDER BY grp;

-- @case non_utf8_text_roundtrip
-- @feature select,cast,string_function
-- Invalid UTF-8 TEXT bytes must stay TEXT and round-trip unchanged (00001256).
SELECT id, typeof(b) AS bt, hex(b) AS bh, length(b) AS bl, typeof(agent) AS at, hex(agent) AS ah FROM probe_bytes ORDER BY id;

-- @case correlated_not_exists
-- @feature select,subquery,exists_clause
SELECT o.id AS id, o.k AS k FROM probe_outer o WHERE NOT EXISTS (SELECT 1 FROM probe_inner i WHERE i.k = o.k AND i.n > o.v) ORDER BY o.id;

-- @case correlated_in_subquery
-- @feature select,subquery,in_list
SELECT o.id AS id, o.k AS k FROM probe_outer o WHERE o.k IN (SELECT i.k FROM probe_inner i WHERE i.n > o.v) ORDER BY o.id;

-- ---- round-4: LIKE ESCAPE and COLLATE NOCASE (job 00001283) ----------------
--
-- Shapes the round-4 sweep found refused at lowering. The oracle pins
-- SQLite 3.46.1's exact answers: an escape char quotes the next pattern char
-- (and a trailing escape char never matches), a NULL escape yields NULL, and
-- NOCASE folds ASCII letters only while the column's TEXT affinity still
-- applies before the collation.

-- @case like_escape_query
-- @feature like,like_escape
SELECT 'a%c' LIKE 'a!%c' ESCAPE '!' AS escaped_percent,
       'abc' LIKE 'a!%c' ESCAPE '!' AS escaped_percent_miss,
       'a_c' LIKE 'a!_c' ESCAPE '!' AS escaped_underscore,
       'a!c' LIKE 'a!!c' ESCAPE '!' AS escaped_escape,
       'abc' LIKE 'abc!' ESCAPE '!' AS trailing_escape,
       'abc' NOT LIKE 'a!%c' ESCAPE '!' AS negated_miss,
       'a%c' LIKE 'a%c' AS plain_percent,
       'a%c' LIKE 'a!%c' ESCAPE NULL AS null_escape;

-- @case collate_nocase_query
-- @feature select
SELECT 'ABC' = 'abc' COLLATE NOCASE AS eq_nocase,
       'abc' COLLATE NOCASE = 'ABC' AS eq_nocase_left,
       'ab' < 'AB' COLLATE NOCASE AS lt_nocase,
       'abc' = 'abc' COLLATE NOCASE AS plain_eq,
       'ABC' = 'abc' AS binary_eq;

-- @case collate_nocase_order_query
-- @feature select,order_by
SELECT name FROM (SELECT 'b' AS name UNION ALL SELECT 'A' AS name UNION ALL SELECT 'a' AS name) t ORDER BY name COLLATE NOCASE, name;

CREATE TABLE probe_collate (id INTEGER PRIMARY KEY, s TEXT);
-- @feature insert
INSERT INTO probe_collate (id, s) VALUES (1, '5'), (2, '5X'), (3, 'abc');

-- @case collate_nocase_affinity_query
-- @feature select,cast
SELECT sum(CASE WHEN s COLLATE NOCASE = 5 THEN 1 ELSE 0 END) AS affinity_match,
       sum(CASE WHEN s COLLATE NOCASE = '5x' THEN 1 ELSE 0 END) AS nocase_match
FROM probe_collate;

-- ---- schema-qualified FROM (job 00001297): main.<table> is the database -----
-- @case schema_qualified_from_query
-- @feature select
SELECT name, score FROM main.probe ORDER BY name;
