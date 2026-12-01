from PySide6.QtWidgets import (QDialog, QVBoxLayout, QHBoxLayout, QLabel, QLineEdit,
                               QPushButton, QMessageBox, QTabWidget, QWidget, QCheckBox)
from PySide6.QtCore import Qt

from .binder import AgentBinder
from ..safety import credential
from ..utils.logger import get_logger
from .window_operation import WindowOperation
from .styles import ACCOUNT_FIELD_STYLE, DIALOG_STYLE, LINK_BUTTON_STYLE, PRIMARY_BUTTON_STYLE


class LoginDialog(QDialog):
    def __init__(self, binder: AgentBinder):
        super().__init__()
        self.logger = get_logger(self.__class__.__name__)
        self.binder = binder
        self.user_id = None
        self.saved_token = None
        self.custom_base_url = None  # 自定义服务器地址

        self.setWindowTitle("ChatWithLuoTianyi - 登录/注册")
        self.setFixedSize(420, 404)
        self.setStyleSheet(DIALOG_STYLE + "QTabWidget::tab-bar { left: 20px; }")

        self.tabs = QTabWidget()
        self.tabs.tabBar().setExpanding(False)
        self.login_tab = QWidget()
        self.register_tab = QWidget()

        self.tabs.addTab(self.login_tab, "登录")
        self.tabs.addTab(self.register_tab, "注册")

        self.setup_login_ui()
        self.setup_register_ui()
        for field in (self.l_username, self.l_password, self.r_username, self.r_password,
                      self.r_confirm_password, self.r_invite):
            field.setFixedHeight(44)
        for button in (self.l_btn, self.r_btn):
            button.setFixedHeight(44)
        for button in (self.reset_btn, self.server_btn):
            button.setFixedHeight(28)
        self.l_auto_login.setFixedHeight(26)

        self._setup_auth_shell()
        self._account_operation = WindowOperation(self)
        self._account_operation.completed.connect(self._account_completed)
        self._account_operation.settled.connect(self._account_settled)
        self._account_child = None
        self._account_button = None
        self._account_button_text = None
        self._account_closed = False

        self.tabs.currentChanged.connect(self.update_default_button)
        self.update_default_button(self.tabs.currentIndex())

        cred = credential.load_credentials()
        if cred:
            username, token, do_auto_login, saved_url = cred if len(cred) >= 4 else (*cred, None)
            self.l_auto_login.setChecked(do_auto_login)
            self.l_username.setText(username or "")
            self.saved_token = token
            if saved_url:
                self.custom_base_url = saved_url

    def _setup_auth_shell(self):
        """Keep the existing account tabs in a compact, single-column form."""
        layout = QVBoxLayout(self)
        layout.setContentsMargins(24, 24, 24, 24)
        layout.addWidget(self.tabs)

    def _start_account(self, action, button, child=None, **values):
        if self._account_closed or self._account_operation.busy:
            return
        try:
            request = self.binder.prepare_account_request(action, **values)
        except Exception as exc:
            QMessageBox.critical(child or self, "请求失败", str(exc))
            return
        self._account_child = child
        self._account_button = button
        self._account_button_text = button.text()
        self.tabs.setEnabled(False)
        button.setText("处理中…")
        button.setEnabled(False)
        cancelled = self._account_operation.start(request)
        if child is not None:
            child.finished.connect(lambda _result, token=cancelled: token.set())
            child.destroyed.connect(lambda _obj=None, token=cancelled: token.set())
            for field in child.findChildren(QLineEdit):
                field.setEnabled(False)

    def _account_settled(self):
        if self._account_closed:
            return
        self.tabs.setEnabled(True)
        try:
            if self._account_child is None or self._account_child.isVisible():
                self._account_button.setEnabled(True)
                self._account_button.setText(self._account_button_text)
                if self._account_child is not None:
                    for field in self._account_child.findChildren(QLineEdit):
                        field.setEnabled(True)
        except RuntimeError:
            pass  # 子窗口可能已实际删除；只恢复仍存活的父窗口。

    def _account_completed(self, request, result):
        child = self._account_child
        if self._account_closed:
            return
        try:
            if child is not None and not child.isVisible():
                return
        except RuntimeError:
            return
        if request.context != self.binder.account_context():
            return
        try:
            success, message = self.binder.apply_account_result(request, result)
        except Exception as exc:
            success, message = False, str(exc)
        if not success:
            QMessageBox.critical(child or self, "请求失败", message)
        elif request.action == "login":
            self.accept()
        elif request.action == "register":
            QMessageBox.information(self, "成功", "注册成功，请登录")
            self.tabs.setCurrentIndex(0)
        elif request.action == "reset":
            QMessageBox.information(child, "成功", "账号重置成功，请使用新账号登录")
            self.l_username.setText(request.username)
            self.tabs.setCurrentIndex(0)
            child.accept()
        elif request.action == "server":
            self.custom_base_url = request.base_url
            QMessageBox.information(child, "成功", "服务器地址验证成功，地址已保存")
            child.accept()

    def done(self, result):
        self._account_closed = True
        self._account_operation.close()
        super().done(result)

    def update_default_button(self, index):
        # Qt 的默认按钮属于整个对话框，切页时只保留当前页的主动作。
        self.l_btn.setDefault(index == 0)
        self.r_btn.setDefault(index == 1)

    def keyPressEvent(self, event):
        if event.key() == Qt.Key.Key_Escape:
            # 取消登录会结束客户端启动，仅显式关闭窗口才走该路径。
            event.accept()
            return
        super().keyPressEvent(event)

    def try_auto_login(self) -> bool:
        try:
            if self.l_auto_login.isChecked() and self.saved_token and self.l_username.text():
                self.logger.info("Attempting auto login...")
                ret = self.binder.on_auto_login(self.l_username.text(), self.saved_token)
                if ret:
                    self.logger.info("Auto login successful")
                    return True
                else:
                    self.logger.info("Auto login failed")
                    self.saved_token = None
                    self.l_auto_login.setChecked(False)
                    credential.save_credentials(self.l_username.text(), None, False)
        except Exception as e:
            self.logger.error(f"Auto login exception: {e}")
        return False

    def setup_login_ui(self):
        layout = QVBoxLayout()
        layout.setContentsMargins(20, 20, 20, 20)
        layout.setSpacing(0)
        style = ACCOUNT_FIELD_STYLE

        self.l_username = QLineEdit()
        self.l_username.setPlaceholderText("用户名")
        self.l_username.setStyleSheet(style)

        self.l_password = QLineEdit()
        self.l_password.setPlaceholderText("密码")
        self.l_password.setEchoMode(QLineEdit.EchoMode.Password)
        self.l_password.setStyleSheet(style)

        self.l_auto_login = QCheckBox("自动登录")
        self.l_auto_login.setStyleSheet("padding: 0;")

        self.l_btn = QPushButton("登录")
        self.l_btn.setAutoDefault(False)
        self.l_btn.clicked.connect(self.do_login)
        self.l_btn.setStyleSheet(
            PRIMARY_BUTTON_STYLE + "QPushButton { font-size: 16px; padding: 8px; border-radius: 8px; }"
        )

        self.reset_btn = QPushButton("重置账号")
        self.reset_btn.setAutoDefault(False)
        self.reset_btn.setStyleSheet(
            LINK_BUTTON_STYLE
        )
        self.reset_btn.clicked.connect(self.open_reset_account_dialog)

        self.server_btn = QPushButton("服务器地址")
        self.server_btn.setAutoDefault(False)
        self.server_btn.setStyleSheet(
            LINK_BUTTON_STYLE
        )
        self.server_btn.clicked.connect(self.open_server_settings_dialog)

        layout.addWidget(self.l_username)
        layout.addSpacing(14)
        layout.addWidget(self.l_password)
        layout.addSpacing(10)
        layout.addWidget(self.l_auto_login)
        layout.addSpacing(20)
        layout.addWidget(self.l_btn)
        layout.addSpacing(20)
        actions = QHBoxLayout()
        actions.setSpacing(20)
        actions.addWidget(self.reset_btn, 1)
        actions.addWidget(self.server_btn, 1)
        layout.addLayout(actions)
        layout.addStretch()
        self.login_tab.setLayout(layout)

    def setup_register_ui(self):
        layout = QVBoxLayout()
        layout.setContentsMargins(20, 20, 20, 20)
        layout.setSpacing(0)
        style = ACCOUNT_FIELD_STYLE

        self.r_username = QLineEdit()
        self.r_username.setPlaceholderText("用户名")
        self.r_username.setStyleSheet(style)

        self.r_password = QLineEdit()
        self.r_password.setPlaceholderText("密码")
        self.r_password.setEchoMode(QLineEdit.EchoMode.Password)
        self.r_password.setStyleSheet(style)

        self.r_confirm_password = QLineEdit()
        self.r_confirm_password.setPlaceholderText("确认密码")
        self.r_confirm_password.setEchoMode(QLineEdit.EchoMode.Password)
        self.r_confirm_password.setStyleSheet(style)

        self.r_invite = QLineEdit()
        self.r_invite.setPlaceholderText("邀请码")
        self.r_invite.setStyleSheet(style)

        self.r_btn = QPushButton("注册")
        self.r_btn.setAutoDefault(False)
        self.r_btn.clicked.connect(self.do_register)
        self.r_btn.setStyleSheet(
            PRIMARY_BUTTON_STYLE + "QPushButton { font-size: 16px; padding: 8px; border-radius: 8px; }"
        )

        layout.addWidget(self.r_username)
        layout.addSpacing(14)
        layout.addWidget(self.r_password)
        layout.addSpacing(14)
        layout.addWidget(self.r_confirm_password)
        layout.addSpacing(14)
        layout.addWidget(self.r_invite)
        layout.addSpacing(22)
        layout.addWidget(self.r_btn)
        layout.addStretch()
        self.register_tab.setLayout(layout)

    def do_login(self):
        if self._account_operation.busy:
            return
        username = self.l_username.text()
        password = self.l_password.text()
        do_auto_login = self.l_auto_login.isChecked()
        
        if not username or not password:
            QMessageBox.warning(self, "错误", "请输入用户名和密码")
            return
            
        self._start_account("login", self.l_btn, username=username, password=password, remember=do_auto_login)

    def do_register(self):
        if self._account_operation.busy:
            return
        username = self.r_username.text()
        password = self.r_password.text()
        confirm_password = self.r_confirm_password.text()
        invite = self.r_invite.text()
        
        if not username or not password or not confirm_password or not invite:
            QMessageBox.warning(self, "错误", "请填写所有信息")
            return

        if password != confirm_password:
            QMessageBox.warning(self, "错误", "两次输入的密码不一致")
            return
            
        self._start_account("register", self.r_btn, username=username, password=password, invite=invite)

    def open_reset_account_dialog(self):
        """打开重置账号对话框"""
        if self._account_operation.busy:
            return
        dialog = QDialog(self)
        dialog.setWindowTitle("重置账号")
        dialog.setFixedSize(400, 316)
        layout = QVBoxLayout(dialog)
        layout.setContentsMargins(20, 20, 20, 20)
        layout.setSpacing(10)

        desc = QLabel("输入已使用的邀请码和新账号信息来重置账号：")
        desc.setWordWrap(True)
        desc.setStyleSheet("font-size: 13px; color: #526470;")
        layout.addWidget(desc)

        invite_input = QLineEdit()
        invite_input.setPlaceholderText("已使用的邀请码")
        layout.addWidget(invite_input)

        username_input = QLineEdit()
        username_input.setPlaceholderText("新用户名")
        layout.addWidget(username_input)

        password_input = QLineEdit()
        password_input.setPlaceholderText("新密码")
        password_input.setEchoMode(QLineEdit.EchoMode.Password)
        layout.addWidget(password_input)

        confirm_input = QLineEdit()
        confirm_input.setPlaceholderText("确认新密码")
        confirm_input.setEchoMode(QLineEdit.EchoMode.Password)
        layout.addWidget(confirm_input)

        btn = QPushButton("确认重置")
        btn.setStyleSheet(PRIMARY_BUTTON_STYLE + """
            QPushButton { background: #C84D55; color: white; border-color: #C84D55; padding: 8px; }
            QPushButton:hover { background: #B8424A; border-color: #B8424A; }
            QPushButton:pressed { background: #A63840; border-color: #A63840; }
            QPushButton:focus { border-color: #FFFFFF; }
        """)
        layout.addWidget(btn)

        def do_reset():
            if self._account_operation.busy:
                return
            invite = invite_input.text().strip()
            new_username = username_input.text().strip()
            new_password = password_input.text().strip()
            confirm = confirm_input.text().strip()

            if not invite or not new_username or not new_password or not confirm:
                QMessageBox.warning(dialog, "错误", "请填写所有信息")
                return
            if new_password != confirm:
                QMessageBox.warning(dialog, "错误", "两次输入的密码不一致")
                return

            self._start_account("reset", btn, child=dialog, username=new_username, password=new_password, invite=invite)

        btn.clicked.connect(do_reset)
        dialog.exec()

    def open_server_settings_dialog(self):
        """打开服务器地址设置对话框"""
        if self._account_operation.busy:
            return
        dialog = QDialog(self)
        dialog.setWindowTitle("服务器地址设置")
        dialog.setFixedSize(400, 216)
        layout = QVBoxLayout(dialog)
        layout.setContentsMargins(20, 20, 20, 20)
        layout.setSpacing(10)

        desc = QLabel("输入自定义服务器地址（URL），输入后会自动验证连接：")
        desc.setWordWrap(True)
        desc.setStyleSheet("font-size: 13px; color: #526470;")
        layout.addWidget(desc)

        url_input = QLineEdit()
        url_input.setPlaceholderText("例如：https://your-server.com:60030")
        if self.custom_base_url:
            url_input.setText(self.custom_base_url)
        layout.addWidget(url_input)

        btn = QPushButton("验证并保存")
        btn.setStyleSheet(PRIMARY_BUTTON_STYLE + "QPushButton { padding: 8px; }")
        layout.addWidget(btn)

        def do_verify():
            if self._account_operation.busy:
                return
            url = url_input.text().strip().rstrip("/")
            if not url:
                QMessageBox.warning(dialog, "错误", "请输入服务器地址")
                return

            # 自动补全协议头
            if not url.startswith("http://") and not url.startswith("https://"):
                url = "https://" + url

            self._start_account("server", btn, child=dialog, server_url=url)

        btn.clicked.connect(do_verify)
        dialog.exec()
