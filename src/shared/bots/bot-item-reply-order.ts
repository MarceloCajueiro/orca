import type { BotItemQuickReply } from './bot-item-ask'

/** The order an open question's reply rows show and number: recommended first, the others in the agent's order. */
export function botItemRepliesInRowOrder(
  replies: readonly BotItemQuickReply[]
): BotItemQuickReply[] {
  return [...replies.filter((reply) => reply.recommended), ...replies.filter((r) => !r.recommended)]
}
