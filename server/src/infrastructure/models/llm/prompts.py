"""
Prompt模板管理器

管理和渲染各种Prompt模板
"""

import json
from pathlib import Path
from typing import Any, Dict, List, Optional

from jinja2 import Environment, StrictUndefined, Template, meta

from src.utils.logger import get_logger

RenderedPrompt = str | list[dict[str, str]]


class MessagePromptTemplate:
    """按声明顺序渲染消息，静态原文不经过模板引擎。"""

    def __init__(self, name: str, messages: list, version: str = ""):
        if not isinstance(messages, list) or not messages:
            raise ValueError(f"{name}.messages 必须为非空数组")
        self.name = name
        self.version = version
        self.messages = messages
        env = Environment(undefined=StrictUndefined)
        variables = set()
        self.parts = []
        for index, item in enumerate(messages):
            path = f"{name}.messages[{index}]"
            if not isinstance(item, dict) or item.get("role") not in ("system", "user", "assistant"):
                raise ValueError(f"{path} 角色无效")
            self.parts.append((item["role"], self._compile(item, path, env, variables)))
        self.var_list = sorted(variables)

    @staticmethod
    def _compile(item, path, env, variables):
        if set(item) == {"role", "content"} and isinstance(item["content"], str) and item["content"]:
            return item["content"]
        if set(item) != {"role", "template"}:
            raise ValueError(f"{path} 须提供唯一的 content 或 template")
        source = item["template"]
        if isinstance(source, list) and all(isinstance(line, str) for line in source):
            source = "\n".join(source)
        if not isinstance(source, str) or not source:
            raise ValueError(f"{path} 模板无效")
        try:
            variables.update(meta.find_undeclared_variables(env.parse(source)))
            return env.from_string(source)
        except Exception as exc:
            raise ValueError(f"{path} 编译失败: {exc}") from exc

    def render(self, **kwargs) -> list[dict[str, str]]:
        result = []
        for index, (role, part) in enumerate(self.parts):
            try:
                content = part if isinstance(part, str) else part.render(**kwargs)
            except Exception as exc:
                raise ValueError(f"{self.name}.messages[{index}] 渲染失败: {exc}") from exc
            result.append({"role": role, "content": content})
        return result

    def get_variables(self) -> list[str]:
        return self.var_list.copy()


class PromptTemplate:
    """Prompt模板类"""

    def __init__(self, template_str: str, var_list: list[str] = [], name: str = ""):
        """初始化模板

        Args:
            template_str: 模板字符串
            name: 模板名称
        """
        self.name = name
        self.template_str = template_str
        self.var_list = var_list
        self.template: Template = Template(template_str)

    def render(self, **kwargs) -> str:
        """渲染模板

        Args:
            **kwargs: 模板变量

        Returns:
            渲染后的文本
        """
        # kwargs 应该有 self.var_list 中的所有变量
        missing_vars = [var for var in self.var_list if var not in kwargs]
        if missing_vars:
            raise ValueError(f"缺少模板变量: {missing_vars}")
        try:
            return self.template.render(**kwargs)
        except Exception as e:
            raise ValueError(f"模板渲染失败: {e}")

    def get_variables(self) -> List[str]:
        """获取模板变量列表

        Returns:
            变量名列表
        """
        return self.var_list


Prompt = PromptTemplate | MessagePromptTemplate


class PromptManager:
    """Prompt管理器

    管理洛天依Agent的各种Prompt模板
    """

    def __init__(self, config: Dict[str, Any]):
        """初始化Prompt管理器

        Args:
            config: 配置字典
        """
        self.logger = get_logger(__name__)
        self.config = config
        self.templates: Dict[str, Prompt] = {}

        # 从配置文件加载模板
        if "template_dir" in config:
            self._load_templates_from_dir(config["template_dir"])
        else:
            self.logger.warning("未指定模板目录，未加载任何模板")

        self.logger.info(f"Prompt管理器初始化完成，加载模板数: {len(self.templates)}")

    def _load_templates_from_dir(self, template_dir: str) -> None:
        """从目录加载模板文件

        Args:
            template_dir: 模板目录路径
        """

        template_path = Path(template_dir)
        if not template_path.exists():
            self.logger.warning(f"模板目录不存在: {template_dir}")
            return

        for file_path in template_path.glob("*.json"):
            try:
                with open(file_path, "r", encoding="utf-8") as f:
                    template_data = json.load(f)

                # 曲库工具也在此目录存储独立的 prompt 资源。
                if "template" not in template_data and "messages" not in template_data and "prompt" in template_data:
                    continue
                template_data.setdefault("name", file_path.stem)
                self.add_template_from_json(template_data)
            except Exception as exc:
                raise ValueError(f"加载模板失败 {file_path}: {exc}") from exc

    def get_template(self, name: str) -> Optional[Prompt]:
        """获取模板

        Args:
            name: 模板名称

        Returns:
            模板对象，如果不存在则返回None
        """
        return self.templates.get(name)

    def render_template(self, name: str, **kwargs) -> RenderedPrompt:
        """渲染指定模板

        Args:
            name: 模板名称
            **kwargs: 模板变量

        Returns:
            渲染后的文本

        Raises:
            ValueError: 模板不存在或渲染失败
        """
        template = self.get_template(name)
        if not template:
            raise ValueError(f"模板不存在: {name}")

        return template.render(**kwargs)

    def add_template_from_json(self, json_data: Dict[str, Any]) -> None:
        """从JSON数据添加模板

        Args:
            json_data: 包含模板信息的字典
        """
        name = json_data.get("name", "")
        if "messages" in json_data:
            if not name or "template" in json_data:
                raise ValueError("消息模板缺少名称或同时配置了 template")
            self.templates[name] = MessagePromptTemplate(name, json_data["messages"], json_data.get("version", ""))
            return
        template_str = json_data.get("template", "")
        if isinstance(template_str, list):
            template_str = "\n".join(template_str)

        if not name or not template_str:
            raise ValueError("JSON数据中缺少'name'或'template'字段")

        var_list = self._extract_template_variables(template_str)
        self.templates[name] = PromptTemplate(template_str, var_list, name)
        self.logger.info(f"添加模板: {name}")

    def add_template_from_file(self, file_path: str) -> None:
        """从JSON文件添加模板

        Args:
            file_path: 模板文件路径
        """
        try:
            with open(file_path, "r", encoding="utf-8") as f:
                json_data = json.load(f)
            self.add_template_from_json(json_data)
        except Exception as e:
            raise ValueError(f"加载模板文件失败 {file_path}: {e}")

    def add_template_from_str(self, name: str, template_str: str) -> None:
        """添加新模板

        Args:
            name: 模板名称
            template_str: 模板字符串
        """
        var_list = self._extract_template_variables(template_str)
        self.templates[name] = PromptTemplate(template_str, var_list, name)
        self.logger.info(f"添加模板: {name}")

    def remove_template(self, name: str) -> bool:
        """移除模板

        Args:
            name: 模板名称

        Returns:
            是否成功移除
        """
        if name in self.templates:
            del self.templates[name]
            self.logger.info(f"移除模板: {name}")
            return True
        return False

    def list_templates(self) -> List[str]:
        """列出所有模板名称

        Returns:
            模板名称列表
        """
        return list(self.templates.keys())

    def get_template_info(self, name: str) -> Optional[Dict[str, Any]]:
        """获取模板信息

        Args:
            name: 模板名称

        Returns:
            模板信息字典
        """
        template = self.get_template(name)
        if not template:
            return None

        if isinstance(template, MessagePromptTemplate):
            return {"name": name, "messages": template.messages, "variables": template.var_list}
        return {"name": template.name, "template": template.template_str, "variables": template.var_list}

    def _extract_template_variables(self, template_str: str) -> List[str]:
        """提取模板中的变量

        Args:
            template_str: 模板字符串

        Returns:
            变量名列表
        """
        import re

        # 简单的变量提取（可以改进）
        # 匹配形如 {{ variable }} 或 {{ object.property }} 的模板变量
        pattern = r"\{\{\s*(\w+)(?:\.\w+)*\s*\}\}"
        variables = re.findall(pattern, template_str)
        return list(set(variables))
