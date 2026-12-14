import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mfiles_app/theme/app_colors.dart';
import 'package:provider/provider.dart';

import '../widgets/network_banner.dart';
import '../services/mfiles_service.dart';

import '../models/vault.dart';
import '../widgets/sheet_kit.dart';

class LoginVaultScreen extends StatefulWidget {
  const LoginVaultScreen({super.key});

  @override
  State<LoginVaultScreen> createState() => _LoginVaultScreenState();
}

class _LoginVaultScreenState extends State<LoginVaultScreen>
    with SingleTickerProviderStateMixin {
  final TextEditingController _usernameController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();

  bool _loading = false;
  bool  _proceedLoading = false;
  bool _showPassword = false;
  bool _showingVaults = false;
  List<Vault> _vaults = [];
  Vault? _selectedVault;

  String? _usernameError;

  late final AnimationController _animController;
  late final Animation<Offset> _loginSlide;
  late final Animation<Offset> _vaultSlide;
  late final Animation<double> _vaultFade;

  static const _primaryBlue = AppColors.primary;
  static const _accentBlue = AppColors.primary;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );

    _loginSlide = Tween<Offset>(
      begin: Offset.zero,
      end: const Offset(-1.5, 0),
    ).animate(CurvedAnimation(parent: _animController, curve: Curves.easeInOut));

    _vaultSlide = Tween<Offset>(
      begin: const Offset(1.5, 0),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _animController, curve: Curves.easeInOut));

    _vaultFade = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _animController, curve: const Interval(0.4, 1.0)),
    );
    // If we landed here because MFilesService forced a session reset
    // (expired JWT or a stale M-Files vault session), let the user know
    // why instead of leaving them to wonder.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final s = context.read<MFilesService>();
      if (s.sessionExpired) {
        s.sessionExpired = false;
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text(
                "You've been signed out because your session expired. Please log in again."),
            backgroundColor: Colors.orange.shade800,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            duration: const Duration(seconds: 4),
          ),
        );
      }
    });
  }

  @override
  void dispose() {
    _animController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  String _friendlyLoginError(Object e) {
    final msg = e.toString().toLowerCase();
    if (msg.contains('401') || msg.contains('unauthorized')) {
      return 'Invalid username or password.';
    }
    if (msg.contains('socketexception') ||
        msg.contains('failed host lookup') ||
        msg.contains('network')) {
      return 'Network error. Check your connection and try again.';
    }
    return 'Login failed. Please try again.';
  }

  // Reduces a full server address like "http://192.168.2.100:8080" down
  // to just the host, so the badge stays compact. Falls back to the raw
  // address if it can't be parsed.
  String _serverHost(String? address) {
    if (address == null || address.isEmpty) return '';
    final uri = Uri.tryParse(address);
    if (uri != null && uri.host.isNotEmpty) {
      return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    }
    return address;
  }

  Future<void> _logout() async {
    final s = context.read<MFilesService>();
    await s.logout();

    if (!mounted) return;
    await _animController.reverse();
    setState(() {
      _vaults = [];
      _selectedVault = null;
      _passwordController.clear();
      _loading = false;
      _proceedLoading = false;
      _showingVaults = false;
    });
  }

  Future<void> _changeServer() async {
    final mFilesService = context.read<MFilesService>();
    await mFilesService.logout(); // clear tokens — different server likely means a different user/vault context
    if (!mounted) return;
    Navigator.pushReplacementNamed(context, '/server_address');
  }

  void _login() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text;
    final mFilesService = context.read<MFilesService>();

    setState(() {
      _usernameError = username.isEmpty ? 'This field is required' : null;
    });
    if (_usernameError != null) return;

    setState(() => _loading = true);

    try {
      final success = await mFilesService.login(username, password);
      if (!success) throw Exception('Login failed. Check credentials.');

      FocusManager.instance.primaryFocus?.unfocus();

      // Tell the OS to save these credentials to Google Password Manager / Keychain
      TextInput.finishAutofillContext(shouldSave: true);

      final vaults = await mFilesService.getUserVaults();
      if (vaults.isEmpty) throw Exception('No vaults available for this user.');

      setState(() {
        _vaults = vaults;
        _selectedVault = null;
      });
      _animController.forward();
    } catch (e) {
      // Don't save credentials if login failed
      TextInput.finishAutofillContext(shouldSave: false);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_friendlyLoginError(e)),
          backgroundColor: Colors.red.shade700,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          duration: const Duration(seconds: 4),
        ),
      );
    }
    setState(() => _loading = false);
  }

  // ── VAULT SELECTOR ──
  Widget _buildVaultSelector() {
    final hasSelection = _selectedVault != null;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: _vaults.isEmpty ? null : _showVaultPickerSheet,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: context.colors.inputFill,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color:
                hasSelection
                    ? context.colors.brand.withOpacity(0.4)
                    : context.colors.inputBorder,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _selectedVault?.name ?? 'Select a repository',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  color: hasSelection ? context.colors.textPrimary : context.colors.textSecondary,
                ),
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: context.colors.textTertiary),
          ],
        ),
      ),
    );
  }

  // ── PROCEED BUTTON ──
  Widget _buildProceedButton() {
    final tones = SheetTones.of(context);
    return ElevatedButton(
      onPressed:
          (_selectedVault == null || _proceedLoading) ? null : _proceedToVault,
      style: ElevatedButton.styleFrom(
        backgroundColor: tones.actionFill,
        foregroundColor: Colors.white,
        // While loading, stay solid blue (don't flip to the "disabled" look).
        disabledBackgroundColor:
            _proceedLoading ? tones.actionFill : tones.disabledFill,
        disabledForegroundColor:
            _proceedLoading ? Colors.white : tones.disabledText,
        elevation: 0,
        padding: const EdgeInsets.symmetric(vertical: 16),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      child:
          _proceedLoading
              ? const SizedBox(
                height: 20,
                width: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                ),
              )
              : const Text(
                'Proceed to repository',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
    );
  }

  void _showVaultPickerSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder:
          (_) => _VaultPickerSheet(
            vaults: _vaults,
            selected: _selectedVault,
            onSelected: (v) {
              setState(() => _selectedVault = v);
              Navigator.pop(context);
            },
          ),
    );
  }

  void _proceedToVault() async {
    if (_selectedVault == null) return;

    final mFilesService = context.read<MFilesService>();
    mFilesService.selectedVault = _selectedVault!;

    setState(() => _proceedLoading = true);

    try {
      await mFilesService.fetchMFilesUserId();
      if (mounted) {
        Navigator.pushReplacementNamed(context, '/home');
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error setting up vault: $e'),
            backgroundColor: Colors.red.shade700,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _proceedLoading = false);
    }
  }

  /// Shows the forgot-password bottom sheet modal.
  void _showForgotPasswordSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const _ForgotPasswordSheet(),
    );
  }

  // ── SERVER BADGE ──
  // Shows which server the user is about to log into, with a compact
  // "Change" action next to it — replaces the old top-right corner button.
  Widget _buildServerBadge() {
    final address = context.watch<MFilesService>().serverAddress;
    final host = _serverHost(address);
    if (host.isEmpty) return const SizedBox.shrink();

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.dns_outlined, size: 14, color: Colors.white70),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              host,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Container(width: 1, height: 12, color: Colors.white24),
          const SizedBox(width: 10),
          InkWell(
            onTap: _loading ? null : _changeServer,
            child: const Text(
              'Change',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                decoration: TextDecoration.underline,
                decorationColor: Colors.white70,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _primaryBlue,
      body: NetworkBanner(
        child: GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),  // ← ADD THIS
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // ── SERVER BADGE (address + change server) ──
                if (_vaults.isEmpty) _buildServerBadge(),
                // Logo Section
                Container(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: Image.asset(
                      'assets/alignsysnew.png',
                      height: 85,
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
                const SizedBox(height: 22),

                // Animated area: login form slides out, vault picker slides in
                    ClipRect(
                      child: Stack(
                        children: [
                          // ── LOGIN FORM ──
                          ExcludeFocus(
                            excluding: _showingVaults,
                            child: IgnorePointer(
                              ignoring: _showingVaults,
                              child: SlideTransition(
                                position: _loginSlide,
                                child: Column(
                                  children: [
                                    const Text(
                                      'Welcome back',
                                      style: TextStyle(
                                        fontSize: 18,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.white,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    _buildCard(
                                      child: AutofillGroup(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            _buildTextField(
                                              controller: _usernameController,
                                              label: 'Email / Username',
                                              icon: Icons.person_outline,
                                              keyboardType:
                                                  TextInputType.emailAddress,
                                              errorText: _usernameError,
                                              autofillHints: const [
                                                AutofillHints.username,
                                                AutofillHints.email,
                                              ],
                                            ),
                                            const SizedBox(height: 16),
                                            _buildTextField(
                                              controller: _passwordController,
                                              label: 'Password',
                                              icon: Icons.lock_outline,
                                              obscureText: !_showPassword,
                                              autofillHints: const [
                                                AutofillHints.password,
                                              ],
                                              suffixIcon: IconButton(
                                                icon: Icon(
                                                  _showPassword
                                                      ? Icons.visibility
                                                      : Icons.visibility_off,
                                                  color: Colors.grey.shade600,
                                                ),
                                                onPressed:
                                                    () => setState(
                                                      () =>
                                                          _showPassword =
                                                              !_showPassword,
                                                    ),
                                              ),
                                            ),
                                            const SizedBox(height: 12),

                                            // ── FORGOT PASSWORD LINK ──
                                            Align(
                                              alignment: Alignment.centerRight,
                                              child: TextButton(
                                                onPressed:
                                                    _showForgotPasswordSheet,
                                                style: TextButton.styleFrom(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        vertical: 4,
                                                        horizontal: 0,
                                                      ),
                                                  minimumSize: Size.zero,
                                                  tapTargetSize:
                                                      MaterialTapTargetSize
                                                          .shrinkWrap,
                                                ),
                                                child: Text(
                                                  'Forgot password?',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color: _accentBlue
                                                        .withOpacity(0.85),
                                                    fontWeight: FontWeight.w500,
                                                  ),
                                                ),
                                              ),
                                            ),

                                            const SizedBox(height: 12),
                                            _loading
                                                ? const Center(
                                                  child: CircularProgressIndicator(
                                                    valueColor:
                                                        AlwaysStoppedAnimation<
                                                          Color
                                                        >(_accentBlue),
                                                  ),
                                                )
                                                : ElevatedButton(
                                                  onPressed: _login,
                                                  style: ElevatedButton.styleFrom(
                                                    backgroundColor:
                                                        _primaryBlue,
                                                    foregroundColor:
                                                        Colors.white,
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          vertical: 16,
                                                        ),
                                                    shape: RoundedRectangleBorder(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            12,
                                                          ),
                                                    ),
                                                    elevation: 2,
                                                  ),
                                                  child: const Text(
                                                    'Login',
                                                    style: TextStyle(
                                                      fontSize: 16,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),

                      // ── VAULT PICKER ──
                      SlideTransition(
                        position: _vaultSlide,
                        child: FadeTransition(
                          opacity: _vaultFade,
                          child: Column(
                            children: [
                              const Text(
                                'Choose your repository',
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(height: 12),
                              _buildCard(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Builder(
                                      builder: (ctx) {
                                        final tones = SheetTones.of(ctx);
                                        return Row(
                                          children: [
                                            Container(
                                              width: 32,
                                              height: 32,
                                              decoration: BoxDecoration(
                                                color: tones.vaultTile,
                                                borderRadius:
                                                    BorderRadius.circular(9),
                                              ),
                                              child: Icon(
                                                Icons.storage_rounded,
                                                color: tones.vaultIcon,
                                                size: 17,
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Text(
                                              'Select repository',
                                              style: TextStyle(
                                                fontSize: 15,
                                                fontWeight: FontWeight.w600,
                                                color:
                                                    ctx.colors.textPrimary,
                                              ),
                                            ),
                                          ],
                                        );
                                      },
                                    ),
                                    const SizedBox(height: 12),

                                    // ── VAULT SELECTOR DROPDOWN ──
                                    _buildVaultSelector(),

                                    const SizedBox(height: 16),

                                    _buildProceedButton(),

                                    const SizedBox(height: 12),
                                    TextButton.icon(
                                      onPressed: _logout,
                                      icon: Icon(
                                        Icons.arrow_back,
                                        size: 16,
                                        color: context.colors.textSecondary,
                                      ),
                                      label: Text(
                                        'Back to login',
                                        style: TextStyle(color: context.colors.textSecondary),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    )
    )
    );
  }

  Widget _buildCard({required Widget child}) {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: context.colors.shadow,
            blurRadius: 20,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    TextInputType? keyboardType,
    bool obscureText = false,
    String? errorText,
    Widget? suffixIcon,
    List<String>? autofillHints,
  }) {
    return TextField(
      controller: controller,
      textInputAction: TextInputAction.next, // or .done on the last field
      onSubmitted: (_) => FocusScope.of(context).nextFocus(),
      keyboardType: keyboardType,
      obscureText: obscureText,
      autofillHints: autofillHints,
      decoration: InputDecoration(
        labelText: label,
        prefixIcon: Icon(icon, color: AppColors.primary),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: context.colors.inputBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(
              color: Color.fromRGBO(25, 76, 129, 1), width: 2),
        ),
        errorText: errorText,
        filled: true,
        fillColor: context.colors.inputFill,
        suffixIcon: suffixIcon,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Forgot Password Bottom Sheet
// ---------------------------------------------------------------------------

/// Isolated widget so it carries its own state and doesn't rebuild the parent.
class _ForgotPasswordSheet extends StatefulWidget {
  const _ForgotPasswordSheet();

  @override
  State<_ForgotPasswordSheet> createState() => _ForgotPasswordSheetState();
}

enum _ResetState { idle, loading, success, error }

class _ForgotPasswordSheetState extends State<_ForgotPasswordSheet> {
  final _emailController = TextEditingController();
  _ResetState _state = _ResetState.idle;
  String? _emailError;
  String _errorMessage = '';

  static const _primaryBlue = AppColors.primary;
  static const _accentBlue = Color.fromRGBO(25, 76, 129, 1);

  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  bool _isValidEmail(String email) {
    return RegExp(r'^[\w\-.]+@([\w\-]+\.)+[\w\-]{2,}$').hasMatch(email);
  }

  Future<void> _submit() async {
    final email = _emailController.text.trim();

    setState(() {
      _emailError = email.isEmpty
          ? 'Please enter your email address.'
          : !_isValidEmail(email)
              ? 'Please enter a valid email address.'
              : null;
    });

    if (_emailError != null) return;

    setState(() => _state = _ResetState.loading);

    try {
      await context.read<MFilesService>().requestPasswordReset(email);
      if (mounted) setState(() => _state = _ResetState.success);
    } catch (e) {
      if (mounted) {
        setState(() {
          _state = _ResetState.error;
          _errorMessage = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    //sheet background + rounded corners + padding + bottom inset for keyboard
    return Container(
      padding: EdgeInsets.fromLTRB(24, 24, 24, 24 + bottomInset),
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Handle bar
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: context.colors.divider,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 20),

          // Icon + title
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _primaryBlue.withOpacity(0.08),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.lock_reset, color: _accentBlue, size: 22),
              ),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Reset your password',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.bold,
                      color: _primaryBlue,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    "We'll email you a reset link.",
                    style: TextStyle(fontSize: 13, color: context.colors.textSecondary),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 24),

          // ── SUCCESS STATE ──
          if (_state == _ResetState.success) ...[
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: context.colors.successSurface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: context.colors.successBorder),
              ),
              child: Row(
                children: [
                  Icon(Icons.check_circle_outline,
                      color: context.colors.successText, size: 22),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Check your inbox! If an account exists for ${_emailController.text.trim()}, you\'ll receive a reset link shortly.',
                      style: TextStyle(
                          color: context.colors.successText, fontSize: 14),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () => Navigator.pop(context),
              style: ElevatedButton.styleFrom(
                backgroundColor: _primaryBlue,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              child: const Text('Done',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            ),
          ]

          // ── IDLE / LOADING / ERROR STATE ──
          else ...[
            TextField(
              controller: _emailController,
              keyboardType: TextInputType.emailAddress,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Email address',
                prefixIcon:
                    const Icon(Icons.email_outlined, color: _accentBlue),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12)),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: context.colors.inputBorder),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: _accentBlue, width: 2),
                ),
                errorText: _emailError,
                filled: true,
                fillColor: context.colors.inputFill,
              ),
            ),

            // Inline error banner (API-level errors)
            if (_state == _ResetState.error) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: context.colors.dangerSurface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: context.colors.dangerBorder),
                ),
                child: Row(
                  children: [
                    Icon(Icons.error_outline,
                        color: context.colors.dangerText, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _errorMessage,
                        style: TextStyle(
                            color: context.colors.dangerText, fontSize: 13),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: _state == _ResetState.loading ? null : _submit,
              style: ElevatedButton.styleFrom(
                backgroundColor: _primaryBlue,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
                disabledBackgroundColor: context.colors.surfaceSunken,
                elevation: 2,
              ),
              child: _state == _ResetState.loading
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        valueColor:
                            AlwaysStoppedAnimation<Color>(_accentBlue),
                      ),
                    )
                  : const Text(
                      'Send Reset Link',
                      style: TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w600),
                    ),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text('Cancel',
                  style: TextStyle(color: context.colors.textSecondary)),
            ),
          ],
        ],
      ),
    );
  }
}

// ----------------------------------VAULT PICKER-----------------------------------------
class _VaultPickerSheet extends StatelessWidget {
  final List<Vault> vaults;
  final Vault? selected;
  final ValueChanged<Vault> onSelected;

  const _VaultPickerSheet({
    required this.vaults,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      initialChildSize: 0.6,
      minChildSize: 0.3,
      maxChildSize: 0.85,
      expand: false,
      builder: (sheetContext, scrollController) {
        final c = sheetContext.colors;
        final tones = SheetTones.of(sheetContext);
        final bottomInset = MediaQuery.of(sheetContext).padding.bottom;

        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          child: Container(
            color: c.surfaceElevated,
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Hairline highlight on the top edge (tonal elevation)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: 1,
                  child: ColoredBox(color: tones.topEdge),
                ),
                Column(
                  children: [
                    const SizedBox(height: 10),
                    // Handle bar
                    Container(
                      width: 36,
                      height: 5,
                      decoration: BoxDecoration(
                        color: tones.handle,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // ── Blue banner (same as the in-app switcher) ──
                    // Text on the banner is always white: the banner is blue
                    // in both modes, so theme text colours don't belong here.
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.symmetric(horizontal: 16),
                      padding: const EdgeInsets.fromLTRB(14, 14, 12, 14),
                      decoration: BoxDecoration(
                        color: AppColors.primary,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 48,
                            height: 48,
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.35),
                                width: 1.5,
                              ),
                            ),
                            child: const Icon(
                              Icons.storage_rounded,
                              color: Colors.white,
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Padding(
                              padding: EdgeInsets.only(top: 5),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Select repository',
                                    style: TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.white,
                                    ),
                                  ),
                                  SizedBox(height: 2),
                                  Text(
                                    "Choose where you'd like to work",
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.white70,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          CircleIconButton(
                            tooltip: 'Close',
                            onTap: () => Navigator.pop(sheetContext),
                            child: const Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),

                    const SizedBox(height: 14),

                    // ── Repository list ──
                    Expanded(
                      child:
                          vaults.isEmpty
                              ? Center(
                                child: Text(
                                  'No repositories available',
                                  style: TextStyle(
                                    color: c.textSecondary,
                                    fontSize: 13,
                                  ),
                                ),
                              )
                              : ListView(
                                controller: scrollController,
                                padding: EdgeInsets.fromLTRB(
                                  16,
                                  0,
                                  16,
                                  bottomInset + 16,
                                ),
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(14),
                                    child: Material(
                                      color: tones.group,
                                      child: Column(
                                        children: [
                                          for (
                                            var i = 0;
                                            i < vaults.length;
                                            i++
                                          ) ...[
                                            if (i > 0)
                                              Padding(
                                                padding: const EdgeInsets.only(
                                                  left: 60,
                                                ),
                                                child: Divider(
                                                  height: 1,
                                                  thickness: 1,
                                                  color: tones.hairline,
                                                ),
                                              ),
                                            _buildRow(
                                              vault: vaults[i],
                                              isSelected:
                                                  vaults[i].guid ==
                                                  selected?.guid,
                                              tones: tones,
                                              textPrimary: c.textPrimary,
                                              textSecondary: c.textSecondary,
                                              textTertiary: c.textTertiary,
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Unlike the in-app switcher, the selected row stays tappable here
  /// (you may want to change your mind before proceeding).
  Widget _buildRow({
    required Vault vault,
    required bool isSelected,
    required SheetTones tones,
    required Color textPrimary,
    required Color textSecondary,
    required Color textTertiary,
  }) {
    if (isSelected) {
      return SheetRow(
        icon: Icons.storage_rounded,
        iconColor: tones.vaultIcon,
        tileColor: tones.vaultTile,
        title: vault.name,
        titleColor: textPrimary,
        titleWeight: FontWeight.w600,
        trailing: Container(
          width: 22,
          height: 22,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: tones.actionFill,
          ),
          child: const Icon(Icons.check_rounded, size: 14, color: Colors.white),
        ),
        onTap: () => onSelected(vault),
      );
    }
    return SheetRow(
      icon: Icons.storage_rounded,
      iconColor: textSecondary,
      tileColor: tones.tile,
      title: vault.name,
      titleColor: textPrimary,
      trailing: Icon(
        Icons.chevron_right_rounded,
        size: 20,
        color: textTertiary,
      ),
      onTap: () => onSelected(vault),
    );
  }
}