import { SettingsHeader } from "../../shared/ui/SettingsHeader";
import React, { useEffect, useState } from "react";
import {
  Image,
  KeyboardAvoidingView,
  Platform,
  ScrollView,
  StyleSheet,
  Text,
  TextInput,
  TouchableOpacity,
  View,
} from "react-native";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import type { AccountSession } from "../account/credentials";

import {
  preferenceRequest,
  Key,
  Draft,
  Target,
  Result,
} from "./getPreferences";
import { AppTheme, THEMES } from "../../shared/ui/theme";

interface PreferencesScreenProps {
  session: AccountSession;
  onClose: () => void;
  theme?: AppTheme;
}

const labels = {
  address: "称呼 · 天依怎么叫你",
  expression: "表达习惯",
  wish: "相处愿望",
  proposal: "提出新的正式约定",
};
const examples = {
  address: "小林",
  expression: "难过时先听我说",
  wish: "像朋友一样聊",
  proposal: "你愿意教我学音乐吗？",
};
const keys = Object.keys(labels) as Key[];

export default function PreferencesScreen({
  session,
  onClose,
  theme = THEMES.light,
}: PreferencesScreenProps) {
  const insets = useSafeAreaInsets();
  const [saved, setSaved] = useState<Result>({});
  const [draft, setDraft] = useState<Draft>({});
  const [rejected, setRejected] = useState<Draft>({});
  const [feedback, setFeedback] = useState<Result>({});
  const [busy, setBusy] = useState(true);
  const [stale, setStale] = useState(false);
  useEffect(() => {
    let active = true;
    preferenceRequest(session)
      .then((r) => {
        if (active) setSaved(r);
      })
      .catch(() => {
        if (active) setFeedback({ message: "读取失败，请重新读取" });
      })
      .finally(() => {
        if (active) setBusy(false);
      });
    return () => {
      active = false;
    };
  }, [session]);
  const effective = saved.effective;
  const changes: Draft = {};
  for (const k of keys) {
    const value = draft[k];
    if (
      value?.trim() &&
      value !== rejected[k] &&
      value !== effective?.[k === "proposal" ? "agreement" : k]
    )
      changes[k] = value;
  }
  async function send(edit?: Draft | Target) {
    if (busy) return;
    setBusy(true);
    setFeedback({});
    try {
      const r = await preferenceRequest(session, saved.revision, edit);
      setFeedback(r);
      setStale(["CONFLICT", "UNAVAILABLE"].includes(r.code ?? ""));
      if (!r.effective) return;
      setSaved(r);
      const next = { ...draft },
        blocked = { ...rejected };
      for (const k of keys) {
        if (r.decisions?.[k] === "rejected") blocked[k] = draft[k];
        if (
          r.decisions?.[k] === "accepted" ||
          edit === k ||
          (edit === "agreement" && k === "proposal")
        ) {
          delete next[k];
          delete blocked[k];
        }
      }
      setDraft(next);
      setRejected(blocked);
    } catch {
      setFeedback({ message: "暂时无法确认结果，请重新读取并核对草稿。" });
      setStale(true);
    } finally {
      setBusy(false);
    }
  }
  const disabled = busy || !effective || stale;
  function button(title: string, onPress: () => void, off = disabled) {
    return (
      <TouchableOpacity
        disabled={off}
        onPress={onPress}
        style={{ paddingVertical: 10, opacity: off ? 0.45 : 1 }}
      >
        <Text style={{ color: theme.accent, fontWeight: "600" }}>{title}</Text>
      </TouchableOpacity>
    );
  }
  return (
    <KeyboardAvoidingView
      behavior={Platform.OS === "ios" ? "padding" : undefined}
      style={[
        StyleSheet.absoluteFill,
        {
          zIndex: 120,
          backgroundColor: theme.root,
          paddingTop: insets.top,
          paddingBottom: insets.bottom,
        },
      ]}
    >
      <SettingsHeader title="与天依相处" theme={theme} onBack={onClose} />
      <ScrollView
        keyboardShouldPersistTaps="handled"
        contentContainerStyle={{ padding: 20, gap: 14 }}
      >
        <Text style={{ color: theme.textMuted }}>
          通话中的修改从下次通话生效。留空不会清除设置。
        </Text>
        {keys.map((k) => {
          const target = k === "proposal" ? "agreement" : k;
          const value = effective?.[target];
          const refused = rejected[k] !== undefined && draft[k] === rejected[k];
          return (
            <View key={k} style={{ gap: 6 }}>
              {k === "wish" && (
                <Text style={{ fontSize: 18, color: theme.text }}>
                  与天依的关系
                </Text>
              )}
              <Text style={{ color: theme.text, fontWeight: "600" }}>
                {labels[k]}
              </Text>
              <TextInput
                maxLength={500}
                editable={!disabled}
                placeholder={"例如 " + examples[k]}
                placeholderTextColor={theme.textMuted}
                value={draft[k] ?? (k === "proposal" ? "" : (value ?? ""))}
                onChangeText={(v) => setDraft((prev) => ({ ...prev, [k]: v }))}
                style={{
                  borderWidth: 1,
                  borderRadius: 12,
                  borderColor: theme.border,
                  padding: 12,
                  color: theme.text,
                  backgroundColor: theme.inputBackground,
                }}
              />
              <Text style={{ color: theme.textMuted }}>
                {feedback.fields?.includes(k)
                  ? "未通过审核 · "
                  : refused
                    ? "未接受 · "
                    : feedback.decisions?.[k] === "accepted"
                      ? "已接受 · "
                      : ""}
                {k === "proposal" ? "当前正式约定" : "生效值"}　
                {value ||
                  (k === "address"
                    ? "你"
                    : k === "proposal"
                      ? "未约定"
                      : "默认")}
              </Text>
              {value &&
                button(k === "proposal" ? "解除约定" : "清除", () =>
                  send(target),
                )}
              {refused &&
                button("重新提出这一项", () => send({ [k]: draft[k] }))}
            </View>
          );
        })}
        {feedback.source === "tianyi" ? (
          <View style={{ flexDirection: "row", gap: 10 }}>
            <Image
              source={require("../../assets/images/tianyi_icon.png")}
              style={{ width: 40, height: 40, borderRadius: 20 }}
            />
            <Text
              style={{
                flex: 1,
                color: theme.text,
                backgroundColor: theme.inputBackground,
                borderRadius: 14,
                padding: 12,
              }}
            >
              {feedback.message}
            </Text>
          </View>
        ) : (
          <Text style={{ color: theme.text }}>
            {busy
              ? "请稍候…"
              : feedback.message &&
                "系统 · " + feedback.message + " " + (feedback.trace_id ?? "")}
          </Text>
        )}
        {feedback.agreement_change === "exited" && (
          <Text style={{ color: theme.text }}>天依已退出原约定</Text>
        )}
        {(stale || !effective) &&
          button("重新读取，保留草稿", () => send(), busy)}
        <TouchableOpacity
          disabled={disabled || !Object.keys(changes).length}
          onPress={() => send(changes)}
          style={{
            backgroundColor: theme.accent,
            borderRadius: 14,
            padding: 14,
            opacity: disabled || !Object.keys(changes).length ? 0.5 : 1,
          }}
        >
          <Text
            style={{ color: "#fff", fontWeight: "600", textAlign: "center" }}
          >
            提交本次修改
          </Text>
        </TouchableOpacity>
      </ScrollView>
    </KeyboardAvoidingView>
  );
}
