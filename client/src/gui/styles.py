"""原生 Qt 轻量样式：浅色表面、清晰字段与天依蓝主动作。"""

SCROLLBAR_STYLE = """
    QScrollBar:vertical { background: transparent; width: 10px; margin: 0; }
    QScrollBar::handle:vertical { background: #B8CBD6; min-height: 24px; border-radius: 5px; }
    QScrollBar::handle:vertical:hover { background: #7DA9BF; }
    QScrollBar::add-line:vertical, QScrollBar::sub-line:vertical { height: 0; }
    QScrollBar::add-page:vertical, QScrollBar::sub-page:vertical { background: none; }
"""

DIALOG_STYLE = """
    QDialog { background: #F2F8FC; }
    QLabel, QCheckBox { color: #1F3340; }
    QCheckBox { font-size: 14px; spacing: 8px; }
    QCheckBox:disabled { color: #6D7F8A; }
    QLineEdit, QTextEdit, QPlainTextEdit, QComboBox {
        background: #FFFFFF;
        color: #1F3340;
        border: 1px solid #DBE7F0;
        border-radius: 6px;
        font-size: 14px;
        padding: 6px;
        selection-background-color: #CCEFFF;
        selection-color: #1F3340;
    }
    QLineEdit:hover, QTextEdit:hover, QPlainTextEdit:hover, QComboBox:hover { border-color: #B3D6E9; }
    QLineEdit:focus, QTextEdit:focus, QPlainTextEdit:focus, QComboBox:focus {
        border: 2px solid #66CCFF;
        padding: 5px;
    }
    QLineEdit:disabled, QTextEdit:disabled, QPlainTextEdit:disabled, QComboBox:disabled {
        background: #EDF2F6;
        color: #6D7F8A;
        border-color: #DCE5EC;
    }
    QComboBox QLineEdit, QComboBox QLineEdit:focus {
        background: transparent;
        border: none;
        border-radius: 0;
        padding: 0;
    }
    QComboBox { padding-right: 28px; }
    QComboBox:focus { padding-right: 27px; }
    QComboBox::drop-down {
        subcontrol-origin: padding;
        subcontrol-position: top right;
        width: 26px;
        background: transparent;
        border: none;
        border-top-right-radius: 5px;
        border-bottom-right-radius: 5px;
    }
    QComboBox::down-arrow {
        image: url(res/gui/chevron_down.png);
        width: 12px;
        height: 8px;
    }
    QComboBox::drop-down:hover { background: #E6F4FC; }
    QComboBox QAbstractItemView {
        background: #FFFFFF;
        color: #1F3340;
        selection-background-color: #E6F4FC;
        selection-color: #1F3340;
        border: 1px solid #DBE7F0;
    }
    QPushButton {
        background: #FFFFFF;
        color: #304553;
        border: 1px solid #DBE7F0;
        border-radius: 6px;
        padding: 6px 12px;
        font-size: 14px;
        font-weight: 500;
    }
    QPushButton:hover { background: #E6F4FC; border-color: #B3D6E9; }
    QPushButton:pressed { background: #D6EDFA; }
    QPushButton:focus { border-color: #66CCFF; }
    QPushButton:disabled { background: #EDF2F6; color: #6D7F8A; border-color: #DCE5EC; }
    QTabWidget::pane { background: transparent; border: none; }
    QTabBar::tab {
        background: transparent;
        color: #526470;
        font-size: 14px;
        padding: 6px 16px;
        border: none;
        border-bottom: 2px solid transparent;
    }
    QTabBar::tab:selected { color: #1F3340; font-weight: 600; border-bottom-color: #66CCFF; }
    QTabBar::tab:hover { color: #66CCFF; }
    QTabBar::tab:disabled { color: #6D7F8A; border-bottom-color: #DCE5EC; }
    QScrollArea { background: transparent; border: none; }
""" + SCROLLBAR_STYLE

TITLE_STYLE = """
    QLabel { font-size: 20px; font-weight: 600; color: #1F3340; background: transparent; }
"""

PRIMARY_BUTTON_STYLE = """
    QPushButton {
        background: #66CCFF;
        color: #FFFFFF;
        border: 1px solid #66CCFF;
        border-radius: 8px;
        padding: 8px 14px;
        font-size: 14px;
        font-weight: 600;
    }
    QPushButton:hover { background: #4DC2FF; border-color: #4DC2FF; }
    QPushButton:pressed { background: #33A5EB; border-color: #33A5EB; }
    QPushButton:focus { border-color: #FFFFFF; }
    QPushButton:disabled { background: #D6E5ED; color: #6D7F8A; border-color: #D6E5ED; }
"""

ACCOUNT_FIELD_STYLE = """
    QLineEdit { font-size: 16px; padding: 9px 12px; }
    QLineEdit:focus { padding: 8px 11px; }
"""

LINK_BUTTON_STYLE = """
    QPushButton {
        background: transparent;
        color: #66CCFF;
        border: 1px solid transparent;
        border-radius: 4px;
        padding: 2px 8px;
        font-size: 14px;
    }
    QPushButton:hover { background: #E6F4FC; color: #66CCFF; }
    QPushButton:focus { border-color: #66CCFF; }
    QPushButton:disabled { color: #6D7F8A; }
"""

TOOL_BUTTON_STYLE = """
    QPushButton {
        background: transparent; color: #1F3340; border: 1px solid transparent;
        border-radius: 6px; padding: 0;
    }
    QPushButton:hover { background: #E6F4FC; border-color: #DBE7F0; }
    QPushButton:pressed { background: #D6EDFA; }
    QPushButton:focus { border-color: #66CCFF; }
    QPushButton:disabled { background: #EDF2F6; color: #6D7F8A; border-color: #DCE5EC; }
"""

MENU_STYLE = """
    QMenu { background: #FFFFFF; color: #1F3340; border: 1px solid #DBE7F0; padding: 4px; font-size: 14px; }
    QMenu::item { padding: 7px 20px; border-radius: 4px; }
    QMenu::item:selected { background: #E6F4FC; color: #1F3340; }
    QMenu::item:disabled { color: #6D7F8A; }
"""
