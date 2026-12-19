import React, { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, FlatList, Keyboard, StyleSheet, Text, TouchableOpacity, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';
import type { AccountSession } from '../account/credentials';
import type { AppTheme } from '../../shared/ui/theme';
import { MessageItem } from './ChatBubbles';
import { VoiceInputBar } from './VoiceInputBar';
import { VoiceRecordingOverlay } from './VoiceRecordingOverlay';
import type { useChatLogic } from './useChatLogic';
import { useHistoryLogic } from './useHistoryLogic';
import { useChatScroll } from './useChatScroll';

interface Props {
  chat: ReturnType<typeof useChatLogic>;
  session: AccountSession;
  theme: AppTheme;
  topOffset: number;
}
export function ChatScreen({ chat, session, theme, topOffset }: Props) {
  const { username, token } = session;
  const { inputText, messages, canSend, canSendImage, setInputText, addHistoryMessage,
    handleSendText, handleSendImage, handleToggleAgentAudio, toggleVoicePlayback, retryVoice, voiceInput } = chat;
  const insets = useSafeAreaInsets();
  const [keyboardHeight, setKeyboardHeight] = useState(0);
  const [inputHeight, setInputHeight] = useState(40);
  const [historyRequested, setHistoryRequested] = useState(false);
  const { loadHistory, historyLoading, hasConfirmedPage } = useHistoryLogic(addHistoryMessage, chat.cacheReady);
  const scroll = useChatScroll(chat.scrollIntents, chat.acknowledgeScrollIntents, () => {
    if (username && token && chat.cacheReady && (chat.autoHistory || historyRequested)) {
      void loadHistory(username, token);
    }
  });
  useEffect(() => {
    const showSubscription = Keyboard.addListener('keyboardDidShow', (e) => {
      setKeyboardHeight(e.endCoordinates.height);
    });
    const hideSubscription = Keyboard.addListener('keyboardDidHide', () => {
      setKeyboardHeight(0);
    });

    return () => {
      showSubscription.remove();
      hideSubscription.remove();
    };
  }, []);

  const initialHistoryAttempt = useRef<number | null>(null);
  useEffect(() => {
    if (historyLoading || hasConfirmedPage || initialHistoryAttempt.current === chat.historyRecovery) return;
    if (username && token && chat.cacheReady && chat.autoHistory) {
      if (loadHistory(username, token, { fromLatest: true })) initialHistoryAttempt.current = chat.historyRecovery;
    }
  }, [username, token, loadHistory, historyLoading, hasConfirmedPage, chat.cacheReady, chat.autoHistory, chat.historyRecovery]);

  const loadHistoryFromFooter = async () => {
    if (!chat.cacheReady && !await chat.retryCache()) return;
    setHistoryRequested(true);
    const request = loadHistory(username, token);
    if (request) {
      initialHistoryAttempt.current = chat.historyRecovery;
      await request;
    }
  };

  const renderFooter = () => {
    if (!historyLoading) {
      return (
        <TouchableOpacity onPress={loadHistoryFromFooter} style={{ padding: 12 }}>
          <Text>加载历史 / 重试</Text>
        </TouchableOpacity>
      );
    }
    return (
      <View style={{ paddingVertical: 20 }}>
        <ActivityIndicator size="small" color="#999" />
      </View>
    );
  };

  return (
    <>
      <View style={{ flex: 1, marginTop: topOffset, marginBottom: keyboardHeight }}>
        <View style={{ flex: 1 }}>
          <FlatList
            ref={scroll.flatListRef}
            data={messages}
            inverted={true}
            maintainVisibleContentPosition={scroll.maintainVisibleContentPosition}
            // 每个回底请求等待对应布局，内容总高度不变时也能收到回调。
            ListHeaderComponent={scroll.layoutKey !== null ? (
              <View key={scroll.layoutKey} collapsable={false} onLayout={scroll.onBottomLayout} />
            ) : null}
            renderItem={({ item }) => <MessageItem session={session} message={item} onToggleAgentAudio={handleToggleAgentAudio} onToggleVoicePlayback={toggleVoicePlayback} onRetryVoice={retryVoice} theme={theme} />}
            keyExtractor={(item) => item.uuid}
            onEndReached={scroll.onEndReached}
            onEndReachedThreshold={0.1}
            ListFooterComponent={renderFooter}
            style={[styles.chatList, { backgroundColor: theme.chatList }]}
            contentContainerStyle={styles.chatListContent}
            showsVerticalScrollIndicator={true}
            onScroll={scroll.onScroll}
            scrollEventThrottle={16}
            onScrollBeginDrag={() => {
              Keyboard.dismiss();
              scroll.onScrollBeginDrag();
            }}
            onScrollEndDrag={scroll.onScrollEndDrag}
            onMomentumScrollBegin={scroll.onMomentumScrollBegin}
            onMomentumScrollEnd={scroll.onMomentumScrollEnd}
          />
          {scroll.unreadNewCount > 0 ? (
            <TouchableOpacity
              accessibilityRole="button"
              onPress={scroll.returnToBottom}
              style={[styles.newMessagesButton, { backgroundColor: theme.accentSoft, borderColor: theme.border }]}
            >
              <Text style={{ color: theme.accentText }}>有 {scroll.unreadNewCount} 条新消息 ↓</Text>
            </TouchableOpacity>
          ) : null}
        </View>

        <View
          style={[
            styles.inputContainer,
            { paddingBottom: Math.max(insets.bottom, 10), backgroundColor: theme.inputBar, borderTopColor: theme.inputBorder },
          ]}
        >
          <VoiceInputBar
            mode={voiceInput.mode}
            inputText={inputText}
            inputHeight={inputHeight}
            onInputHeightChange={setInputHeight}
            onInputChange={setInputText}
            onToggleMode={voiceInput.toggleMode}
            onSendText={handleSendText}
            onSendImage={handleSendImage}
            canSend={canSend}
            canSendImage={canSendImage}
            captureState={voiceInput.captureState}
            pressIn={voiceInput.pressIn}
            pressMove={voiceInput.pressMove}
            pressOut={voiceInput.pressOut}
            cancelBySystem={voiceInput.cancelBySystem}
            theme={theme}
          />
        </View>
      </View>

      {voiceInput.captureState === 'Recording' || voiceInput.captureState === 'CancelZone' ? <VoiceRecordingOverlay elapsedMs={voiceInput.elapsedMs} cancelZone={voiceInput.isCancelZone} meter={voiceInput.smoothedMeter} theme={theme} topInset={insets.top} bottomInset={insets.bottom} /> : null}

    </>
  );
}

const styles = StyleSheet.create({
  chatList: {
    flex: 1,
    backgroundColor: '#E8E8E8',
  },
  chatListContent: {
    paddingTop: 10,
    paddingBottom: 10,
  },
  newMessagesButton: {
    position: 'absolute',
    bottom: 8,
    alignSelf: 'center',
    borderWidth: 1,
    borderRadius: 18,
    paddingHorizontal: 14,
    paddingVertical: 8,
  },
  inputContainer: {
    flexDirection: 'row',
    alignItems: 'center',
    backgroundColor: '#f0f0f0',
    padding: 10,
    borderTopWidth: 1,
    borderTopColor: '#ddd',
  },
});
