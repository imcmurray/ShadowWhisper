import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/routing/app_router.dart';
import '../../../core/theme/app_colors.dart';
import '../domain/room_code.dart';
import '../providers/room_provider.dart';

/// Screen for joining an existing chat room.
///
/// Allows users to enter a room code and shows a "Connecting..." state
/// while the join runs.
class JoinRoomScreen extends ConsumerStatefulWidget {
  const JoinRoomScreen({super.key});

  @override
  ConsumerState<JoinRoomScreen> createState() => _JoinRoomScreenState();
}

class _JoinRoomScreenState extends ConsumerState<JoinRoomScreen> {
  final _formKey = GlobalKey<FormState>();
  final _roomCodeController = TextEditingController();
  bool _isJoining = false;
  String? _errorMessage;

  @override
  void dispose() {
    _roomCodeController.dispose();
    super.dispose();
  }

  Future<void> _joinRoom() async {
    if (_isJoining) return;
    if (!_formKey.currentState!.validate()) return;

    final roomCode = _roomCodeController.text.trim().toLowerCase();

    // Validate room code format
    if (!isJoinableRoomCode(roomCode)) {
      setState(() {
        _errorMessage = 'Room not found';
      });
      return;
    }

    setState(() {
      _isJoining = true;
      _errorMessage = null;
    });

    // Let the connecting state paint before joining
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;

    // Try to join the room
    final result = ref.read(roomProvider.notifier).joinRoom(
      roomCode: roomCode,
      roomName: 'Room',
    );

    // Handle join result
    switch (result) {
      case JoinResult.kicked:
        setState(() {
          _isJoining = false;
          _errorMessage = 'You have been removed from this room and cannot rejoin';
        });
        return;
      case JoinResult.roomFull:
        setState(() {
          _isJoining = false;
          _errorMessage = 'Room is full (maximum 20 participants)';
        });
        return;
      case JoinResult.notFound:
        setState(() {
          _isJoining = false;
          _errorMessage = 'Room not found';
        });
        return;
      case JoinResult.pending:
        // Navigate to waiting room for approval
        if (!mounted) return;
        final displayName = ref.read(currentDisplayNameProvider);
        Navigator.pushReplacementNamed(
          context,
          AppRouter.waitingRoom,
          arguments: WaitingRoomArgs(
            roomCode: roomCode,
            displayName: displayName,
          ),
        );
        return;
      case JoinResult.success:
        // Continue to navigate as new join
        break;
      case JoinResult.reconnected:
        // Reconnected within grace period - show message and navigate
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Reconnected successfully!'),
            backgroundColor: AppColors.success,
            duration: Duration(seconds: 2),
          ),
        );
        Navigator.pushReplacementNamed(
          context,
          AppRouter.chat,
          arguments: ChatScreenArgs(
            roomCode: roomCode,
            roomName: 'Room',
            isCreator: false,
          ),
        );
        return;
    }

    if (!mounted) return;

    // Navigate to chat
    Navigator.pushReplacementNamed(
      context,
      AppRouter.chat,
      arguments: ChatScreenArgs(
        roomCode: roomCode,
        roomName: 'Room',
        isCreator: false,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Join Room'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: _isJoining ? _buildJoiningState() : _buildJoinForm(),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildJoinForm() {
    return Form(
      key: _formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header
          const Icon(
            Icons.login_outlined,
            size: 64,
            color: AppColors.primary,
          ),
          const SizedBox(height: 24),
          Text(
            'Join a Room',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          const SizedBox(height: 8),
          Text(
            'Enter the room code shared with you',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: AppColors.textSecondary,
                ),
          ),
          const SizedBox(height: 32),

          // Room code input
          TextFormField(
            controller: _roomCodeController,
            decoration: InputDecoration(
              labelText: 'Room Code',
              hintText: roomCodeHint,
              prefixIcon: const Icon(Icons.key_outlined),
              errorText: _errorMessage,
            ),
            textInputAction: TextInputAction.done,
            autocorrect: false,
            enableSuggestions: false,
            validator: (value) {
              if (value == null || value.trim().isEmpty) {
                return 'Please enter a room code';
              }
              return null;
            },
            onFieldSubmitted: (_) => _joinRoom(),
          ),
          const SizedBox(height: 32),

          // Join button
          ElevatedButton(
            onPressed: _joinRoom,
            child: const Text('Join Room'),
          ),
          const SizedBox(height: 24),

          // Security note
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.security_outlined,
                  color: AppColors.primary,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Your room code is sent to the signaling server. Others in the room can see your IP address.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: AppColors.textSecondary,
                        ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildJoiningState() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(
          color: AppColors.primary,
        ),
        const SizedBox(height: 32),
        Text(
          'Connecting...',
          style: Theme.of(context).textTheme.titleMedium,
        ),
      ],
    );
  }
}
