"""服务端供应商请求账本。一次业务调用可能有零次、一次或多次请求。"""

import json


class ProviderMetrics:
    def initialize_provider_metrics(self):
        self._execute("""
            CREATE TABLE IF NOT EXISTS provider_requests (
                attempt_id TEXT PRIMARY KEY, started_at TEXT NOT NULL, finished_at TEXT,
                kind TEXT NOT NULL, model TEXT NOT NULL, module TEXT, trace_id TEXT,
                status TEXT NOT NULL, request_id TEXT, response_id TEXT, http_status INTEGER,
                input_tokens INTEGER, output_tokens INTEGER, cached_tokens INTEGER,
                total_tokens INTEGER, error_type TEXT
            )
        """)
        self._execute("CREATE INDEX IF NOT EXISTS provider_time ON provider_requests(started_at)")

        self._execute("""
            CREATE TABLE IF NOT EXISTS rerank_metrics (
                attempt_id TEXT PRIMARY KEY, metrics_json TEXT NOT NULL
            )
        """)

    def record_rerank(self, key, metrics):
        self._execute("INSERT INTO rerank_metrics VALUES (?,?)", (key, json.dumps(metrics)))

    def rerank_summary(self, since):
        query = """FROM provider_requests p JOIN rerank_metrics m USING(attempt_id)
                   WHERE p.started_at>=? AND p.kind='rerank'"""
        totals = self._query_one(
            """SELECT count(*) AS attempts, sum(coalesce(p.input_tokens,p.total_tokens)) AS input_tokens,
               count(coalesce(p.input_tokens,p.total_tokens)) AS reported,
               sum(json_extract(metrics_json,'$.documents')) AS documents,
               sum(json_extract(metrics_json,'$.duplicates')) AS duplicates,
               avg(json_extract(metrics_json,'$.selected')) AS avg_selected,
               avg(json_extract(metrics_json,'$.prompt_chars')) AS avg_prompt_chars,
               count(json_extract(metrics_json,'$.selected')) AS completed """ + query,
            (since,),
        )
        rows = self._query_all(
            """SELECT p.attempt_id,p.started_at,p.request_id,p.model,p.status,
                      coalesce(p.input_tokens,p.total_tokens) AS input_tokens,m.metrics_json """
            + query
            + " ORDER BY p.started_at DESC LIMIT 50",
            (since,),
        )
        for row in rows:
            row.update(json.loads(row.pop("metrics_json")))
        return {**totals, "recent": rows}

    def start_provider_request(self, attempt_id, started_at, kind, model, module, trace_id):
        self._execute(
            """INSERT INTO provider_requests(attempt_id,started_at,kind,model,module,trace_id,status)
               VALUES (?,?,?,?,?,?,'started')""",
            (attempt_id, started_at, kind, model, module, trace_id),
        )

    def finish_provider_request(self, attempt_id, finished_at, status, error_type, result):
        self._execute(
            """UPDATE provider_requests SET finished_at=?,status=?,error_type=?,request_id=?,response_id=?,
               http_status=?,input_tokens=?,output_tokens=?,cached_tokens=?,total_tokens=? WHERE attempt_id=?""",
            (
                finished_at,
                status,
                error_type,
                result.request_id,
                result.response_id,
                result.http_status,
                result.input_tokens,
                result.output_tokens,
                result.cached_tokens,
                result.total_tokens,
                attempt_id,
            ),
        )

    def recent_provider_requests(self, since):
        return self._query_all(
            """SELECT started_at, kind, model, module, status, request_id, response_id,
                      http_status, total_tokens, error_type, attempt_id
               FROM provider_requests WHERE started_at>=? ORDER BY started_at DESC LIMIT 50""",
            (since,),
        )

    def provider_summary(self, since):
        return self._query_all(
            """SELECT kind, model, count(*) AS attempts,
               sum(status='started') AS unfinished, sum(status='success') AS succeeded,
               sum(status='cancelled') AS cancelled, sum(status='network_error') AS network_errors,
               sum(status='http_error') AS http_errors, sum(status='response_error') AS response_errors,
               sum(total_tokens IS NULL) AS missing_usage, sum(total_tokens) AS total_tokens,
               sum(input_tokens) AS input_tokens, sum(output_tokens) AS output_tokens,
               sum(cached_tokens) AS cached_tokens
               FROM provider_requests WHERE started_at>=? GROUP BY kind, model ORDER BY attempts DESC,model""",
            (since,),
        )
