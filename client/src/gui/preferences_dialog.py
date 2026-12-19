"""只在偏好页展示本次天依回应。后台请求不阻塞窗口。"""

from concurrent.futures import ThreadPoolExecutor
from PySide6.QtCore import Qt, QTimer
from PySide6.QtGui import QPixmap
from PySide6.QtWidgets import QDialog, QVBoxLayout, QHBoxLayout, QLabel, QLineEdit, QPushButton

from .styles import DIALOG_STYLE, PRIMARY_BUTTON_STYLE

LABELS = {
    "address": "称呼 · 天依怎么叫你",
    "expression": "表达习惯",
    "wish": "与天依的关系 · 相处愿望",
    "proposal": "提出新的正式约定",
}


class PreferencesDialog(QDialog):
    def __init__(self, network_client, parent=None):
        super().__init__(parent)
        self.network = network_client
        self.setWindowTitle("与天依相处")
        self.setMinimumWidth(520)
        self.setStyleSheet(DIALOG_STYLE)
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.finished.connect(lambda _: self.pool.shutdown(wait=False))
        self.timer = QTimer(self)
        self.timer.timeout.connect(self._poll)
        self.revision = None
        self.effective = {}
        self.rejected = {}
        self.inputs = {}
        self.status = {}
        self.clear_buttons = {}
        self.retry_fields = {}
        layout = QVBoxLayout(self)
        layout.addWidget(QLabel("留空不会清除设置。通话中的修改从下次通话生效。"))
        for key, label in LABELS.items():
            layout.addWidget(QLabel(label))
            row = QHBoxLayout()
            field = QLineEdit()
            field.setMaxLength(500)
            field.textChanged.connect(self._can_save)
            self.inputs[key] = field
            row.addWidget(field)
            clear = QPushButton("解除约定" if key == "proposal" else "清除")
            clear.clicked.connect(lambda _, k=key: self._start(target=k))
            self.clear_buttons[key] = clear
            row.addWidget(clear)
            retry = QPushButton("重新提出")
            retry.clicked.connect(lambda _, k=key: self._start(changes={k: self.inputs[k].text()}))
            self.retry_fields[key] = retry
            row.addWidget(retry)
            layout.addLayout(row)
            self.status[key] = self._label()
            layout.addWidget(self.status[key])
        row = QHBoxLayout()
        self.avatar = QLabel()
        self.avatar.setPixmap(QPixmap("res/gui/tianyi_icon.png").scaledToWidth(42, Qt.SmoothTransformation))
        row.addWidget(self.avatar)
        self.bubble = self._label()
        self.bubble.setStyleSheet("background:#e6f5ff;color:#173856;padding:12px;border-radius:12px")
        row.addWidget(self.bubble, 1)
        layout.addLayout(row)
        self.system = self._label()
        layout.addWidget(self.system)
        self.retry_btn = QPushButton("重新读取并保留草稿")
        self.retry_btn.clicked.connect(lambda: self._start())
        layout.addWidget(self.retry_btn)
        self.save_btn = QPushButton("提交本次修改")
        self.save_btn.setStyleSheet(PRIMARY_BUTTON_STYLE)
        self.save_btn.clicked.connect(lambda: self._start(changes=self.changes()))
        layout.addWidget(self.save_btn)
        self._start()

    @staticmethod
    def _label():
        label = QLabel()
        label.setTextFormat(Qt.PlainText)
        label.setWordWrap(True)
        return label

    @staticmethod
    def _target(key):
        return "agreement" if key == "proposal" else key

    def changes(self):
        return {
            k: v.text()
            for k, v in self.inputs.items()
            if v.text().strip() and v.text() not in (self.effective.get(self._target(k)), self.rejected.get(k))
        }

    def _can_save(self):
        if not hasattr(self, "save_btn"):
            return
        enabled = bool(self.revision) and not self.timer.isActive()
        self.save_btn.setEnabled(enabled and bool(self.changes()))
        for key, field in self.inputs.items():
            field.setEnabled(enabled)
            self.retry_fields[key].setVisible(enabled and self.rejected.get(key) == field.text())
            self.clear_buttons[key].setEnabled(enabled and bool(self.effective.get(self._target(key))))

    def _start(self, *, target=None, changes=None):
        if self.timer.isActive():
            return
        self.system.setText("请稍候…")
        self.retry_btn.hide()
        self.avatar.hide()
        self.bubble.hide()
        self.clearing = target
        self.timer.start(35)
        self._can_save()
        if target or changes:
            data = {"target": self._target(target)} if target else {"changes": changes}
            self.future = self.pool.submit(self.network.overwrite_preferences, dict(data, base_revision=self.revision))
        else:
            self.future = self.pool.submit(self.network.get_preferences)

    def _poll(self):
        if not self.future.done():
            return
        self.timer.stop()
        try:
            result = self.future.result()
            if not result or result.get("code") in ("CONFLICT", "UNAVAILABLE", "PROCESSING"):
                self.revision = None
                self.retry_btn.show()
            self._render(result or {"message": "读取失败"})
        except Exception:
            self.revision = None
            self.retry_btn.show()
            self.system.setText("系统 · 无法确认结果，请重新读取并核对草稿。")
        self._can_save()

    def _render(self, result):
        if result.get("source") == "tianyi":
            self.avatar.show()
            self.bubble.setText(result["message"])
            self.bubble.show()
            self.system.setText("天依已退出原约定" if result["agreement_change"] == "exited" else "")
        else:
            self.system.setText(
                ("系统 · " + result["message"] + " " + result.get("trace_id", "")) if result.get("message") else ""
            )
        previous = self.effective
        if "effective" in result:
            self.effective = result["effective"]
            self.revision = result["revision"]
        for key, field in self.inputs.items():
            decision = result.get("decisions", {}).get(key)
            target = self._target(key)
            value = self.effective.get(target)
            if decision == "rejected":
                self.rejected[key] = field.text()
            elif decision == "accepted" or (
                key != "proposal" and key == self.clearing and result.get("code") == "CLEARED"
            ):
                self.rejected.pop(key, None)
                field.setText("" if key == "proposal" else value or "")
            elif key != "proposal" and field.text() == (previous.get(key) or ""):
                field.setText(value or "")
            prefix = "未通过审核 · " if key in result.get("fields", []) else ""
            if decision == "accepted":
                prefix = "已接受 · "
            if self.rejected.get(key) == field.text():
                prefix = "未接受 · "
            label = "当前正式约定" if key == "proposal" else "生效值"
            default = {"address": "你", "proposal": "未约定"}.get(key, "默认")
            self.status[key].setText(f"{prefix}{label}　{value or default}")
