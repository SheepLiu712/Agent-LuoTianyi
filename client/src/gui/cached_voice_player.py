"""桌面用户语音按播放下载，播放期间保护缓存文件。"""

import threading
from PySide6.QtCore import QObject, Signal, QUrl
from PySide6.QtMultimedia import QMediaPlayer, QAudioOutput


class CachedVoicePlayer(QObject):
    loaded = Signal(int, object, object)
    stopped = Signal(str, str)
    failed = Signal(str)

    def __init__(self, network, parent=None):
        super().__init__(parent)
        self.network = network
        self.generation = 0
        self.current = None
        self.player = QMediaPlayer(self)
        self.output = QAudioOutput(self)
        self.player.setAudioOutput(self.output)
        self.loaded.connect(self.accept)
        self.player.mediaStatusChanged.connect(
            lambda status: self.stop() if status == QMediaPlayer.MediaStatus.EndOfMedia else None
        )
        self.player.errorOccurred.connect(lambda *_: self.error(self.player.errorString()))

    def play(self, uuid):
        self.stop()
        generation = self.generation
        cache = self.network._ensure_cache()
        self.current = (uuid, None, cache)

        def load():
            try:
                result = cache.media(uuid, "user_audio")
            except Exception as error:
                result = error
            self.loaded.emit(generation, result, cache)

        threading.Thread(target=load, daemon=True).start()
        return True

    def accept(self, generation, result, cache):
        if generation != self.generation:
            if not isinstance(result, Exception):
                cache.local.unpin(result)
            return
        if isinstance(result, Exception):
            self.error(str(result))
            return
        self.current = (self.current[0], result, cache)
        self.player.setSource(QUrl.fromLocalFile(str(result)))
        self.player.play()

    def error(self, text):
        self.failed.emit("语音播放失败：" + text)
        self.stop()

    def stop(self):
        self.generation += 1
        self.player.stop()
        # stop() 保留解码器的文件句柄；先卸载媒体源，再解除缓存保护。
        self.player.setSource(QUrl())
        current = self.current
        self.current = None
        if current:
            uuid, path, cache = current
            if path is not None:
                cache.local.unpin(path)
            self.stopped.emit("stopped", uuid)
        return True
