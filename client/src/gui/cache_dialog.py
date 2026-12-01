"""缓存统计与二次确认清理；数据库和媒体工作在后台执行。"""

import threading
from PySide6.QtCore import Signal
from PySide6.QtWidgets import QDialog, QVBoxLayout, QHBoxLayout, QLabel, QComboBox, QPushButton, QMessageBox


class CacheDialog(QDialog):
    result = Signal(object, object)
    cleared = Signal(bool)

    def __init__(self, network, parent=None):
        super().__init__(parent)
        self.network = network
        self.setWindowTitle("缓存管理")
        layout = QVBoxLayout(self)
        self.summary = QLabel("正在统计…")
        layout.addWidget(self.summary)
        layout.addWidget(QLabel("所有清理均不清理天依 TTS 缓存及必要索引，不删除服务端内容。"))
        self.limit = QComboBox()
        self.limit.addItems(["256 MiB", "512 MiB", "1 GiB", "2 GiB"])
        layout.addWidget(QLabel("图片与用户语音缓存上限"))
        layout.addWidget(self.limit)
        self.limit.activated.connect(
            lambda index: self.run(
                lambda: network.cache_action("limit", mib=[256, 512, 1024, 2048][index]), self.show_stats
            )
        )
        row = QHBoxLayout()
        row.addWidget(QLabel("清理"))
        self.mode = QComboBox()
        self.mode.addItems(["超过6个月未使用", "超过3个月未使用", "超过1个月未使用", "全部"])
        row.addWidget(self.mode)
        row.addWidget(QLabel("媒体"))
        self.clear_button = QPushButton("清理")
        row.addWidget(self.clear_button)
        layout.addLayout(row)
        self.clear_button.clicked.connect(
            lambda: self.preview(["older-6m", "older-3m", "older-1m", "media"][self.mode.currentIndex()])
        )
        self.all_button = QPushButton("清理全部本地缓存")
        layout.addWidget(self.all_button)
        self.all_button.clicked.connect(lambda: self.preview("all"))
        self.result.connect(self.finished_work)
        self.run(lambda: network.cache_action("stats"), self.show_stats)

    def run(self, work, callback):
        self.clear_button.setEnabled(False)
        self.all_button.setEnabled(False)
        self.limit.setEnabled(False)

        def worker():
            try:
                value = work()
            except Exception as error:
                value = error
            self.result.emit(value, callback)

        threading.Thread(target=worker, daemon=True).start()

    def finished_work(self, value, callback):
        self.clear_button.setEnabled(True)
        self.all_button.setEnabled(True)
        self.limit.setEnabled(True)
        if isinstance(value, Exception):
            QMessageBox.warning(self, "操作失败", str(value))
            return
        callback(value)

    def show_stats(self, stats):
        sizes = stats["media_bytes"]
        self.summary.setText(
            f"消息：{stats['message_count']} 条\n数据库：{stats['database_bytes']/1024**2:.2f} MiB\n"
            f"图片：{sizes['image']/1024**2:.2f} MiB；用户语音：{sizes['user_audio']/1024**2:.2f} MiB\n"
            f"受保护 TTS：{sizes['assistant_tts']/1024**2:.2f} MiB；合计：{stats['total_bytes']/1024**2:.2f} MiB"
        )
        self.limit.setCurrentIndex([256, 512, 1024, 2048].index(stats["limit_mib"]))

    def preview(self, mode):
        self.run(lambda: self.network.cache_action("clear", mode=mode), lambda result: self.confirm(mode, result))

    def confirm(self, mode, result):
        extra = "同时清除消息与同步记录。" if mode == "all" else ""
        scope = result["scope"]
        text = (
            f"当前服务器：{scope['server']}\n当前账号：{scope['user_id']}\n"
            f"预计清理 {result['media_count']} 个媒体文件，释放 {result['media_bytes']/1024**2:.2f} MiB。\n"
            f"{extra}不清理天依 TTS 缓存及必要索引，保留未决发送。是否继续？"
        )
        if QMessageBox.question(self, "确认清理", text) != QMessageBox.StandardButton.Yes:
            return
        self.run(
            lambda: self.network.cache_action("clear", mode=mode, apply=True), lambda value: self.applied(mode, value)
        )

    def applied(self, mode, value):
        self.cleared.emit(mode == "all")
        QMessageBox.information(
            self,
            "清理完成",
            f"释放媒体 {value['media_bytes']/1024**2:.2f} MiB；跳过 {value['skipped_count']} 个使用中文件。\n不清理天依 TTS 缓存。",
        )
        self.run(lambda: self.network.cache_action("stats"), self.show_stats)

    def reject(self):
        if self.clear_button.isEnabled():
            super().reject()

    def closeEvent(self, event):
        if not self.clear_button.isEnabled():
            event.ignore()
        else:
            super().closeEvent(event)
