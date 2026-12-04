export type ChatScrollIntentKind =
  | 'initial-bottom'
  | 'force-bottom'
  | 'follow-if-near-bottom'
  | 'preserve';

export interface ChatScrollIntent {
  kind: ChatScrollIntentKind;
  seq: number;
  addedCount?: number;
}
