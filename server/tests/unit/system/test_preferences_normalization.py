"""用户偏好存储兼容历史双重 JSON 编码。"""

import json

from src.infrastructure.persistence.preferences import decode


def test_user_store_preferences_normalize_double_encoded_json():
    payload = json.dumps(json.dumps({"relationship": "伙伴"}, ensure_ascii=False), ensure_ascii=False)

    assert decode(payload) == {"relationship": "伙伴"}
