import 'package:conduit_core/models/chat_message.dart';
import 'package:meta/meta.dart';

enum ChatTurnPhase { none, running, completed, failed }

@immutable
class ChatTurnFooterHost {
  const ChatTurnFooterHost({required this.messageId});

  final String messageId;
}

ChatTurnPhase chatTurnPhaseForMessage(
  ChatMessage? message, {
  bool? isStreaming,
}) {
  if (message == null || message.role != 'assistant') {
    return ChatTurnPhase.none;
  }
  if (message.error != null &&
      message.metadata?['openwebuiRecoverableError'] != true) {
    return ChatTurnPhase.failed;
  }
  final effectiveStreaming = isStreaming ?? message.isStreaming;
  // 致学超脑AI：transport 还在 streaming 时活动反馈必须常驻。responseDone 只是
  // done 事件之前发出的中间状态，工具调用等后续处理仍可能继续；若据此提前
  // 进入 completed，「正在思考」会突然消失。只有 transport 真正结束才收尾。
  if (effectiveStreaming) {
    return ChatTurnPhase.running;
  }
  return message.error != null ? ChatTurnPhase.failed : ChatTurnPhase.completed;
}

bool chatTurnPhaseShowsRunningFooter(ChatTurnPhase phase) {
  return phase == ChatTurnPhase.running;
}

bool chatTurnPhaseShowsCompletedFooter(ChatTurnPhase phase) {
  return phase == ChatTurnPhase.completed || phase == ChatTurnPhase.failed;
}
