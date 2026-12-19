from typing import Any

from src.utils.logger import get_logger
from src.world.citywalk.amap_client import AMapClient
from src.world.citywalk.config import load_citywalk_config
from src.world.citywalk.environment_engine import CitywalkEnvironmentEngine
from src.world.citywalk.llm_modules import CitywalkLLMModules
from src.world.citywalk.report_generator import CitywalkReportGenerator
from src.world.citywalk.session_runner import CitywalkSessionRunner


class CitywalkRuntimeService:
    def __init__(self, config: dict[str, Any], llm_client: Any | None = None):
        self.logger = get_logger(__name__)
        self.config = config
        self.llm_client = llm_client

    def run_once(self) -> str | None:
        cfg = load_citywalk_config(self.config)
        client = AMapClient(cfg)
        models = self.llm_client.new_session() if isinstance(self.llm_client, CitywalkLLMModules) else self.llm_client
        environment_engine = CitywalkEnvironmentEngine(cfg, llm_client=models)
        runner = CitywalkSessionRunner(cfg, client, environment_engine=environment_engine, llm_client=models)

        result = runner.run()
        if not result.events and not result.diary_text.strip():
            return None
        report_cfg = cfg.get("report", {})
        generator = CitywalkReportGenerator(
            title_prefix=report_cfg.get("title_prefix", "逛街小洛"),
            history_file=report_cfg.get("history_file", "data/citywalk_reports/citywalk_history.json"),
        )
        output_path = generator.save(result, report_cfg.get("output_dir", "data/citywalk_reports"))

        self.logger.info("城市漫步完成, 见闻数=%s, 报告=%s", len(result.events), output_path)
        return output_path
