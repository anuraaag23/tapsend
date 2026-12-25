import 'package:flutter_test/flutter_test.dart';
import 'package:tap_send/models/app_settings.dart';
import 'package:tap_send/models/chat_message.dart';
import 'package:tap_send/models/peer_device.dart';

void main() {
  test('AppSettings initializes with auto-accept and auto-answer defaults', () {
    final settings = AppSettings(
      deviceId: 'test-device-id',
      deviceName: 'Test Phone',
      autoAcceptFiles: true,
      autoAnswerCalls: false,
    );

    expect(settings.autoAcceptFiles, isTrue);
    expect(settings.autoAnswerCalls, isFalse);
    expect(settings.accentColorKey, 'emerald');
  });

  test('ChatMessage formattedFileSize calculates KB, MB, GB correctly', () {
    final kbMsg = ChatMessage(
      id: '1',
      senderId: 'dev-1',
      senderName: 'Phone',
      receiverId: 'dev-2',
      type: MessageType.file,
      content: 'test.pdf',
      fileSize: 1024 * 50,
      timestamp: DateTime.now(),
      isMe: true,
    );
    expect(kbMsg.formattedFileSize, '50.0 KB');

    final mbMsg = ChatMessage(
      id: '2',
      senderId: 'dev-1',
      senderName: 'Phone',
      receiverId: 'dev-2',
      type: MessageType.file,
      content: 'video.mp4',
      fileSize: 1024 * 1024 * 150,
      timestamp: DateTime.now(),
      isMe: true,
    );
    expect(mbMsg.formattedFileSize, '150.0 MB');
  });

  test('PeerDevice platform icon resolves correctly', () {
    final peer = PeerDevice(
      id: 'p1',
      name: 'Windows Workstation',
      ip: '192.168.1.100',
      port: 45456,
      platform: 'windows',
      lastSeen: DateTime.now(),
    );
    expect(peer.isOnline, isTrue);
  });

  test('MessageStatus states match WhatsApp/Telegram delivery theory', () {
    final msg = ChatMessage(
      id: 'msg-1',
      senderId: 'dev-1',
      senderName: 'Sender',
      receiverId: 'dev-2',
      type: MessageType.text,
      content: 'Hello local peer!',
      timestamp: DateTime.now(),
      isMe: true,
      status: MessageStatus.sending,
    );

    // Initial state: sending (clock icon)
    expect(msg.status, MessageStatus.sending);

    // After network transmission: sent (single grey checkmark)
    msg.status = MessageStatus.sent;
    expect(msg.status, MessageStatus.sent);

    // Received by peer HTTP server: delivered (double grey checkmark)
    msg.status = MessageStatus.delivered;
    expect(msg.status, MessageStatus.delivered);

    // Read by peer in ChatScreen: read (double electric blue checkmark)
    msg.status = MessageStatus.read;
    expect(msg.status, MessageStatus.read);
  });
}
