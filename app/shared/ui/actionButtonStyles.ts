import { StyleSheet } from 'react-native';
import type { AppTheme } from './theme';

// 以偏好设置的“保存设置”和“取消”为统一操作按钮的视觉基准。
export function actionButtonStyles(theme: AppTheme, variant: 'primary' | 'secondary' = 'primary') {
  return {
    container: [styles.container, { backgroundColor: variant === 'primary' ? theme.accent : theme.surfaceAlt }],
    text: [styles.text, { color: variant === 'primary'
      ? theme.name === 'dark' ? '#0F1419' : '#ffffff'
      : theme.textSoft }],
  };
}

export const actionButtonDisabled = { opacity: 0.6 };

const styles = StyleSheet.create({
  container: { minHeight: 48, borderRadius: 10, paddingVertical: 14, paddingHorizontal: 14,
    alignItems: 'center', justifyContent: 'center' },
  text: { fontSize: 15, fontWeight: '700', textAlign: 'center' },
});
