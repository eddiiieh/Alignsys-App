// ignore_for_file: curly_braces_in_flow_control_structures, avoid_print, unused_element

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:mfiles_app/models/group_filter.dart';
import 'package:mfiles_app/models/linked_object_item.dart';
import 'package:mfiles_app/models/view_content_item.dart';
import 'package:mfiles_app/utils/file_icon_resolver.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:public_file_saver/public_file_saver.dart';

import '../models/class_property.dart';
import '../models/lookup_item.dart';
import '../models/object_class.dart';
import '../models/object_comment.dart';
import '../models/object_creation_request.dart';
import '../models/object_file.dart';
import '../models/vault.dart';
import '../models/vault_object_type.dart';
import '../models/view_item.dart';
import '../models/view_object.dart';

import '../navigation/app_navigator.dart';
import '../models/object_version.dart';

/// Result of [MFilesService.createObject]. [objectId] is parsed from the
/// server's response when possible so callers (e.g. the quick-create flow
/// launched from a lookup field's "+" button) can auto-select the new
/// object without an extra round-trip.
class ObjectCreationResult {
  final bool success;
  final int? objectId;

  const ObjectCreationResult({required this.success, this.objectId});
}

class MFilesService extends ChangeNotifier {
  // Auth
  String? accessToken;
  String? refreshToken;
  String? username;
  String? fullname;
  int? userId;
  int? mfilesUserId;

  // Set when we forcibly log the user out due to an expired/broken session,
  // so the login screen can show a friendly one-time message.
  bool sessionExpired = false;

  // DSS (if we end up needing to store these here for any reason)
  String? dssAccessToken;
  String? dssRefreshToken;
  int? dssUserId;
  String? dssCompanyId;

  // ── NEW: stores the logged-in user's email so e-Sign can pass it
  //         to both DSSPostObjectFile and DSSSelfSignPostObjectFile.
  //         Set during login() and restored from SharedPreferences.
  String? userEmail;

  // Vault
  Vault? selectedVault;
  List<Vault> vaults = [];

  // Object types and classes
  List<VaultObjectType> objectTypes = [];
  List<ObjectClass> objectClasses = [];
  final Map<int, ObjectClassesResponse> _classesByObjectType = {};

  // Class properties
  List<ClassProperty> classProperties = [];
  final Map<String, List<ClassProperty>> _classPropsCache = {};

  // Deleted objects
  List<ViewObject> deletedObjects = [];

  /// Returns true if the object is currently in the deleted list.
  bool isObjectDeleted(int objectId) =>
      deletedObjects.any((o) => o.id == objectId);

  // Report objects
  List<ViewObject> reportObjects = [];

  // Views / objects
  List<ViewItem> allViews = [];
  List<ViewItem> commonViews = [];
  List<ViewItem> otherViews = [];

  List<ViewObject> recentObjects = [];
  List<ViewObject> assignedObjects = [];
  List<ViewObject> searchResults = [];

  String currentTab = 'Home';

  // Loading/Error
  bool isLoading = false;
  String? error;

  // View-specific errors
  String? viewsError;
  String? recentError;
  String? assignedError;
  String? deletedError;
  String? reportError;

  bool isAdmin = false;

  // ── SERVER ADDRESS (on-prem/custom deployments) ──
  // User enters ONE value — either a raw IP or a domain. We derive both the
  // auth and API URLs from it using fixed conventions:
  //   IP     → http://<ip>:8003 (auth), http://<ip>:248 (api)
  //   domain → https://auth.<domain>, https://api.<domain>
  // This mirrors how the cloud itself is split (auth.alignsys.tech /
  // api.alignsys.tech) and lets "alignsys.tech" resolve to the same cloud
  // URLs as the hardcoded defaults below, so there's no separate cloud
  // special-case.
  String? _serverAddress;

  String? get serverAddress => _serverAddress;
  bool get hasServerAddress =>
      _serverAddress != null && _serverAddress!.trim().isNotEmpty;

  static const int _onPremAuthPort = 8000;
  static const int _onPremApiPort = 248;
  static const _knownSubdomainPrefixes = {'auth', 'api', 'www', 'edms', 'dss'};

  bool _isIpAddress(String host) =>
      RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host);

  ({String authUrl, String apiUrl}) _resolveServerAddress(String input) {
    final trimmed = input.trim();
    final withScheme = trimmed.contains('://') ? trimmed : 'http://$trimmed';
    final uri = Uri.tryParse(withScheme);
    final host = uri?.host ?? trimmed;

    if (_isIpAddress(host)) {
      final scheme = (uri?.scheme.isNotEmpty ?? false) ? uri!.scheme : 'http';
      return (
        authUrl: '$scheme://$host:$_onPremAuthPort',
        apiUrl: '$scheme://$host:$_onPremApiPort',
      );
    }

    // Domain path — strip a leading known subdomain (e.g. "api." or
    // "auth.") if present, so "api.alignsys.tech" and "alignsys.tech"
    // both resolve the same way.
    final labels = host.split('.');
    var bareDomain = host;
    if (labels.length > 2 && _knownSubdomainPrefixes.contains(labels.first)) {
      bareDomain = labels.skip(1).join('.');
    }

    return (
      authUrl: 'https://auth.$bareDomain',
      apiUrl: 'https://api.$bareDomain',
    );
  }

  String get baseUrl =>
      hasServerAddress
          ? _resolveServerAddress(_serverAddress!).apiUrl
          : 'https://api.alignsys.tech';

  String get authBaseUrl =>
      hasServerAddress
          ? _resolveServerAddress(_serverAddress!).authUrl
          : 'https://auth.alignsys.tech';

  Future<void> setServerAddress(String address) async {
    final normalized = address.trim().replaceAll(RegExp(r'/+$'), '');
    _serverAddress = normalized.isEmpty ? null : normalized;

    final prefs = await SharedPreferences.getInstance();
    if (_serverAddress != null) {
      await prefs.setString('server_address', _serverAddress!);
      await _addToRecentServerAddresses(_serverAddress!, prefs);
    } else {
      await prefs.remove('server_address');
    }
    notifyListeners();
  }

  Future<void> loadServerAddress() async {
    final prefs = await SharedPreferences.getInstance();
    _serverAddress = prefs.getString('server_address');
    notifyListeners();
  }

  // ── RECENT SERVER ADDRESSES ──
  static const _recentServerAddressesKey = 'recent_server_addresses';
  static const _maxRecentServerAddresses = 5;

  List<String> _recentServerAddresses = [];
  List<String> get recentServerAddresses =>
      List.unmodifiable(_recentServerAddresses);

  Future<void> _addToRecentServerAddresses(
    String address,
    SharedPreferences prefs,
  ) async {
    _recentServerAddresses.removeWhere(
      (a) => a.toLowerCase() == address.toLowerCase(),
    );
    _recentServerAddresses.insert(0, address);
    if (_recentServerAddresses.length > _maxRecentServerAddresses) {
      _recentServerAddresses = _recentServerAddresses.sublist(
        0,
        _maxRecentServerAddresses,
      );
    }
    await prefs.setStringList(
      _recentServerAddressesKey,
      _recentServerAddresses,
    );
  }

  Future<void> loadRecentServerAddresses() async {
    final prefs = await SharedPreferences.getInstance();
    _recentServerAddresses =
        prefs.getStringList(_recentServerAddressesKey) ?? [];
    notifyListeners();
  }

  Future<void> removeRecentServerAddress(String address) async {
    _recentServerAddresses.removeWhere((a) => a == address);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _recentServerAddressesKey,
      _recentServerAddresses,
    );
    notifyListeners();
  }

  void _setLoading(bool loading) {
    isLoading = loading;
    notifyListeners();
  }

  void _setError(String? err) {
    error = err;
    notifyListeners();
  }

  void clearError() => _setError(null);

  Map<String, String> get _authHeaders {
    if (accessToken == null) return const <String, String>{};
    return {
      'Authorization': 'Bearer $accessToken',
      'Content-Type': 'application/json',
      'accept': '*/*',
    };
  }

  Map<String, String> get _authHeadersNoJson {
    if (accessToken == null) return const <String, String>{};
    return {'Authorization': 'Bearer $accessToken', 'accept': '*/*'};
  }

  /// Headers for DSS API calls — uses the separate DSS JWT, not the EDMS token.
  /// Falls back to the EDMS token if no DSS token is present (shouldn't happen
  /// in practice but prevents a hard crash).
  Map<String, String> get _dssHeaders {
    final token =
        (dssAccessToken != null && dssAccessToken!.isNotEmpty)
            ? dssAccessToken!
            : (accessToken ?? '');
    return {
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
      'accept': '*/*',
    };
  }

  String get vaultGuidWithBraces {
    if (selectedVault == null) throw Exception('No vault selected');
    return selectedVault!.guid;
  }

  String get vaultGuidNoBraces {
    if (selectedVault == null) throw Exception('No vault selected');
    return selectedVault!.guid.replaceAll(RegExp(r'[{}]'), '');
  }

  int get currentUserId {
    if (mfilesUserId == null) throw Exception('M-Files User ID is not set');
    return mfilesUserId!;
  }

  /// True if a valid DSS session token is present.
  bool get isDssAvailable =>
      dssAccessToken != null && dssAccessToken!.isNotEmpty;

  int? _decodeJwtAndGetUserId(String token) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) {
        print('❌ JWT has ${parts.length} parts, expected 3');
        return null;
      }

      final payload = parts[1];
      print('🔐 JWT payload (raw): ${payload.substring(0, 20)}...');

      final normalized = base64Url.normalize(payload);
      final decoded = utf8.decode(base64Url.decode(normalized));

      print('🔐 JWT decoded: $decoded');

      final payloadMap = json.decode(decoded) as Map<String, dynamic>;

      final userId =
          payloadMap['user_id'] ??
          payloadMap['userId'] ??
          payloadMap['sub'] ??
          payloadMap['id'];

      print('🔐 Extracted userId: $userId (type: ${userId.runtimeType})');

      if (userId is int) return userId;
      if (userId is String) return int.tryParse(userId);
      if (userId is num) return userId.toInt();

      return null;
    } catch (e, stackTrace) {
      print('❌ JWT decode error: $e');
      print('   Stack: $stackTrace');
      return null;
    }
  }

  /// Returns the full decoded JWT payload as a map.
  Map<String, dynamic>? _decodeJwtPayload(String token) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) return null;
      final normalized = base64Url.normalize(parts[1]);
      final decoded = utf8.decode(base64Url.decode(normalized));
      return json.decode(decoded) as Map<String, dynamic>;
    } catch (e) {
      print('❌ JWT payload decode error: $e');
      return null;
    }
  }

  String? dssLoginError; // NEW

  Future<void> _loginToDss(String email, String password) async {
    dssLoginError = null; // reset each attempt
    try {
      debugPrint('🔐 Attempting DSS login for: $email');

      final response = await http.post(
        Uri.parse('https://dssauth.alignsys.tech/api/token/'),
        headers: const {'Content-Type': 'application/json'},
        body: json.encode({'email': email, 'password': password}),
      );

      debugPrint('📡 DSS login response status: ${response.statusCode}');

      if (response.statusCode != 200) {
        dssLoginError = 'HTTP ${response.statusCode}';
        debugPrint('❌ DSS login FAILED: ${response.statusCode}');
        debugPrint('❌ DSS response body: ${response.body}');
        debugPrint('❌ DSS response headers: ${response.headers}');
        return;
      }

      final data = json.decode(response.body);
      final access = data['access'] as String?;
      final refresh = data['refresh'] as String?;

      if (access == null || access.isEmpty) {
        dssLoginError = 'No access token returned';
        debugPrint('❌ DSS login returned no token');
        return;
      }

      dssAccessToken = access;
      dssRefreshToken = refresh;

      final payload = _decodeJwtPayload(access);
      if (payload != null) {
        final id = payload['user_id'] ?? payload['userId'] ?? payload['sub'];
        dssUserId = id is int ? id : int.tryParse('${id ?? ''}');
        final company = payload['companyid'] ?? payload['companyId'];
        dssCompanyId = company?.toString();
        debugPrint(
          '✅ DSS login successful — dssUserId: $dssUserId, companyId: $dssCompanyId',
        );
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('dss_access_token', access);
      if (refresh != null) await prefs.setString('dss_refresh_token', refresh);
      if (dssUserId != null) await prefs.setInt('dss_user_id', dssUserId!);
      if (dssCompanyId != null)
        await prefs.setString('dss_company_id', dssCompanyId!);

      notifyListeners();
    } catch (e, stack) {
      dssLoginError = e.runtimeType.toString();
      debugPrint('❌ DSS login EXCEPTION: $e');
      debugPrint('❌ Stack: $stack');
    }
  }

  Future<bool> _refreshDssToken() async {
    if (dssRefreshToken == null || dssRefreshToken!.isEmpty) {
      debugPrint('⚠️ No DSS refresh token available');
      return false;
    }

    try {
      debugPrint('🔄 Refreshing DSS access token...');

      final response = await http.post(
        Uri.parse('https://dssauth.alignsys.tech/api/token/refresh/'),
        headers: const {'Content-Type': 'application/json'},
        body: json.encode({'refresh': dssRefreshToken}),
      );

      debugPrint('📡 DSS token refresh status: ${response.statusCode}');

      if (response.statusCode != 200) {
        debugPrint(
          '❌ DSS token refresh failed: ${response.statusCode} ${response.body}',
        );
        return false;
      }

      final data = json.decode(response.body);
      final newAccess = data['access'] as String?;

      if (newAccess == null || newAccess.isEmpty) {
        debugPrint('❌ DSS token refresh returned no access token');
        return false;
      }

      dssAccessToken = newAccess;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('dss_access_token', newAccess);

      // Re-extract userId and companyId from the new token
      final payload = _decodeJwtPayload(newAccess);
      if (payload != null) {
        final id = payload['user_id'] ?? payload['userId'] ?? payload['sub'];
        dssUserId = id is int ? id : int.tryParse('${id ?? ''}');
        final company = payload['companyid'] ?? payload['companyId'];
        dssCompanyId = company?.toString();
        if (dssUserId != null) await prefs.setInt('dss_user_id', dssUserId!);
        if (dssCompanyId != null)
          await prefs.setString('dss_company_id', dssCompanyId!);
      }

      debugPrint('✅ DSS token refreshed — dssUserId: $dssUserId');
      notifyListeners();
      return true;
    } catch (e, stack) {
      debugPrint('❌ DSS token refresh EXCEPTION: $e');
      debugPrint('❌ Stack: $stack');
      return false;
    }
  }

  Future<void> saveTokens(
    String access,
    String refresh, {
    String? user,
    String? fullNameValue,
    int? userIdValue,
    // NEW: accept email so we can persist it alongside the token
    String? emailValue,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('access_token', access);
    await prefs.setString('refresh_token', refresh);

    accessToken = access;
    refreshToken = refresh;

    if (user != null) {
      await prefs.setString('username', user);
      username = user;
    }
    if (fullNameValue != null) {
      await prefs.setString('full_name', fullNameValue);
      fullname = fullNameValue;
    }
    if (userIdValue != null) {
      await prefs.setInt('user_id', userIdValue);
      userId = userIdValue;
    }
    // NEW: persist the email for e-Sign use
    if (emailValue != null && emailValue.isNotEmpty) {
      await prefs.setString('user_email', emailValue);
      userEmail = emailValue;
    }

    notifyListeners();
  }

  Future<bool> refreshAccessToken() async {
    if (refreshToken == null || refreshToken!.isEmpty) {
      print('❌ No refresh token available');
      return false;
    }

    try {
      print('🔄 Refreshing access token...');

      final response = await http.post(
        Uri.parse('$authBaseUrl/api/token/refresh/'),
        headers: const {'Content-Type': 'application/json'},
        body: json.encode({'refresh': refreshToken}),
      );

      print('📡 Refresh response status: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        final newAccess = data['access'] as String?;

        if (newAccess != null && newAccess.isNotEmpty) {
          accessToken = newAccess;

          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('access_token', newAccess);

          if (userId == null) {
            userId = _decodeJwtAndGetUserId(newAccess);
            if (userId != null) {
              await prefs.setInt('user_id', userId!);
            }
          }

          print('✅ Access token refreshed successfully');
          notifyListeners();
          return true;
        }
      } else if (response.statusCode == 401) {
        print('❌ Refresh token expired - user needs to log in again');
        return false;
      }

      print('❌ Token refresh failed: ${response.statusCode}');
      return false;
    } catch (e) {
      print('❌ Token refresh error: $e');
      return false;
    }
  }

  /// True if this response indicates the session needs to be re-established —
  /// either the JWT is dead (401), or the M-Files vault session behind the
  /// backend has gone stale (400 "vault is offline" / 0x80040061), which is
  /// the case users currently "fix" by manually logging out and back in.
  bool _looksLikeSessionExpired(http.Response response) {
    if (response.statusCode == 401) return true;
    final body = response.body.toLowerCase();
    if (response.statusCode == 400 &&
        (body.contains('vault is offline') || body.contains('0x80040061'))) {
      return true;
    }
    return false;
  }

  /// True if this response indicates the object is already checked out
  bool _looksLikeCheckedOutConflict(http.Response response) {
    final body = response.body.toLowerCase();
    return response.statusCode == 400 &&
        (body.contains('already checked out') || body.contains('0x800400b1'));
  }

  bool _looksLikeCheckoutVersionConflict(http.Response response) {
    final body = response.body.toLowerCase();
    return response.statusCode == 400 &&
        (body.contains('invalid object version') ||
            body.contains('0x800408a4'));
  }

  Future<http.Response> _authenticatedRequest(
    Future<http.Response> Function() request, {
    bool retryOnAuthFailure = true,
  }) async {
    http.Response response = await request();

    if (_looksLikeSessionExpired(response) && retryOnAuthFailure) {
      print(
        '🔄 Session looks expired (status=${response.statusCode}), attempting to refresh token...',
      );

      final refreshed = (refreshToken != null) && await refreshAccessToken();

      if (refreshed) {
        print('♻️ Retrying original request with new token...');
        response = await request();
        // If the retry succeeded, we're done. If it's STILL failing after a
        // successful JWT refresh, the problem is the backend's M-Files vault
        // session, not our token — refreshing the JWT again won't fix that.
        if (!_looksLikeSessionExpired(response)) {
          return response;
        }
      }

      print(
        '❌ Could not recover session — logging out and redirecting to login',
      );
      await _forceLogoutAndRedirect();
    }

    return response;
  }

  Future<void> _forceLogoutAndRedirect() async {
    sessionExpired = true;
    await logout();
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      '/login',
      (route) => false,
    );
  }

  Future<bool> tryAutoLogin() async {
    final prefs = await SharedPreferences.getInstance();
    final access = prefs.getString('access_token');
    final refresh = prefs.getString('refresh_token');

    if (access == null || access.isEmpty) return false;

    accessToken = access;
    refreshToken = refresh;
    username = prefs.getString('username');
    fullname = prefs.getString('full_name');
    userId = prefs.getInt('user_id') ?? _decodeJwtAndGetUserId(accessToken!);

    notifyListeners();
    return true;
  }

  Future<bool> loadTokens() async {
    final prefs = await SharedPreferences.getInstance();
    accessToken = prefs.getString('access_token');
    refreshToken = prefs.getString('refresh_token');
    username = prefs.getString('username');
    fullname = prefs.getString('full_name');
    userId = prefs.getInt('user_id');

    // NEW: restore persisted email
    userEmail = prefs.getString('user_email');

    print('📦 Loading tokens from SharedPreferences:');
    print(
      '   accessToken: ${accessToken != null ? "present (${accessToken!.length} chars)" : "null"}',
    );
    print('   refreshToken: ${refreshToken != null ? "present" : "null"}');
    print('   username: $username');
    print('   userEmail: $userEmail');
    print('   userId (from prefs): $userId');
    print('   mfilesUserId (from prefs): $mfilesUserId');

    // Restore DSS tokens
    dssAccessToken = prefs.getString('dss_access_token');
    dssRefreshToken = prefs.getString('dss_refresh_token');
    dssUserId = prefs.getInt('dss_user_id');
    dssCompanyId = prefs.getString('dss_company_id');

    if (dssAccessToken != null) {
      final payload = _decodeJwtPayload(dssAccessToken!);
      final exp = payload?['exp'];
      if (exp != null) {
        final expiry = DateTime.fromMillisecondsSinceEpoch((exp as int) * 1000);
        if (DateTime.now().isAfter(expiry)) {
          debugPrint('⚠️ DSS access token expired — attempting refresh');
          dssAccessToken = null; // clear it optimistically
          final refreshed = await _refreshDssToken();
          if (!refreshed) {
            debugPrint(
              '❌ DSS refresh failed — DSS will be unavailable until next login',
            );
          }
        } else {
          debugPrint('✅ DSS access token is valid until $expiry');
        }
      } else {
        debugPrint('⚠️ No exp claim in DSS token, treating as valid');
      }
    }

    print('   dssAccessToken: ${dssAccessToken != null ? "present" : "null"}');
    print('   dssUserId: $dssUserId');

    if (userId == null && accessToken != null) {
      print('   Attempting to decode userId from JWT...');
      userId = _decodeJwtAndGetUserId(accessToken!);
      if (userId != null) {
        print('   ✅ Decoded userId from JWT: $userId');
        await prefs.setInt('user_id', userId!);
      } else {
        print('   ❌ Failed to decode userId from JWT');
      }
    }

    final hasTokens = accessToken != null && refreshToken != null;
    print('   Result: hasTokens = $hasTokens, userId = $userId');

    // Restore relationship dots so they appear instantly on next launch
    _loadRelationshipsCacheFromPrefs(); // fire-and-forget
    _loadCheckoutCacheFromPrefs();
    return hasTokens;
  }

  Future<void> logout() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove('access_token');
    await prefs.remove('refresh_token');
    await prefs.remove('user_id');
    await prefs.remove('mfiles_user_id');
    await prefs.remove('username');
    await prefs.remove('full_name');
    await prefs.remove('user_email'); // NEW
    await prefs.remove('selectedVaultGuid');
    await prefs.remove('vaultGuid');

    // Clear DSS tokens
    await prefs.remove('dss_access_token');
    await prefs.remove('dss_refresh_token');
    await prefs.remove('dss_user_id');
    await prefs.remove('dss_company_id');

    accessToken = null;
    refreshToken = null;
    userId = null;
    fullname = null;
    userEmail = null; // NEW
    mfilesUserId = null;
    selectedVault = null;

    // Clear DSS tokens and info
    dssAccessToken = null;
    dssRefreshToken = null;
    dssUserId = null;
    dssCompanyId = null;

    vaults.clear();
    objectTypes.clear();
    objectClasses.clear();
    _classesByObjectType.clear();

    allViews.clear();
    commonViews.clear();
    otherViews.clear();

    recentObjects.clear();
    assignedObjects.clear();
    searchResults.clear();

    clearExtensionCache();
    clearClassPropertiesCache();
    clearRelationshipsCache();
    clearCheckoutCache();
    clearFileCache();
    clearViewCache();

    isAdmin = false;

    notifyListeners();
  }

  Future<bool> login(String email, String password) async {
    final body = {
      'username': email,
      'password': password,
      'auth_type': 'email',
    };

    debugPrint('🔐 Attempting login for: $email');

    try {} catch (e) {
      debugPrint("Certificate test failed:");
      debugPrint(e.toString());
    }

    http.Response? response;

    try {
      response = await http.post(
        Uri.parse('$authBaseUrl/api/token/'),
        headers: const {'Content-Type': 'application/json'},
        body: json.encode(body),
      );
    } on HandshakeException catch (e) {
      debugPrint('❌ TLS HandshakeException');
      debugPrint(e.toString());
      rethrow;
    } on SocketException catch (e) {
      debugPrint('❌ SocketException');
      debugPrint(e.toString());
      rethrow;
    } on TimeoutException catch (e) {
      debugPrint('❌ TimeoutException');
      debugPrint(e.toString());
      rethrow;
    } catch (e, stack) {
      debugPrint('❌ Login Exception: $e');
      debugPrint(stack.toString());
      rethrow;
    }

    final data = json.decode(response.body);
    debugPrint('📡 Login response body: $data');

    final access = data['access'] as String?;
    final refresh = data['refresh'] as String?;
    final name =
        (data['full_name'] ?? data['name'] ?? data['fullName'] ?? '')
            .toString();

    if (access == null ||
        access.isEmpty ||
        refresh == null ||
        refresh.isEmpty) {
      throw Exception('Login failed: token missing in response');
    }

    accessToken = access;
    refreshToken = refresh;

    // NEW: store the email used to log in
    userEmail = email;

    userId = _decodeJwtAndGetUserId(accessToken!);
    print('🔐 Decoded userId from login token: $userId');

    if (userId == null) {
      print('⚠️ Warning: Could not decode userId from JWT token');
    }

    await saveTokens(
      accessToken!,
      refreshToken!,
      user: email,
      fullNameValue: name.isNotEmpty ? name : null,
      userIdValue: userId,
      emailValue: email, // NEW: persisted so it survives app restarts
    );

    // DSS parallel login — non-fatal if it fails
    //await _loginToDss(email, password);

    print('✅ Login successful, tokens saved');
    return true;
  }

  Future<void> requestPasswordReset(String email) async {
    try {
      final response = await http.post(
        Uri.parse('$authBaseUrl/api/password_reset/'),
        headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
        body: 'email=${Uri.encodeComponent(email)}',
      );

      if (response.statusCode != 200 &&
          response.statusCode != 201 &&
          response.statusCode != 204) {
        throw Exception(
          'Password reset failed: ${response.statusCode} — ${response.body}',
        );
      }
    } on HandshakeException catch (e) {
      debugPrint('❌ TLS HandshakeException');
      debugPrint(e.toString());
      rethrow;
    } on SocketException catch (e) {
      debugPrint('❌ SocketException');
      debugPrint(e.toString());
      rethrow;
    } on TimeoutException catch (e) {
      debugPrint('❌ TimeoutException');
      debugPrint(e.toString());
      rethrow;
    } catch (e, stack) {
      debugPrint('❌ Login Exception: $e');
      debugPrint(stack.toString());
      rethrow;
    }
  }

  Future<List<Vault>> getUserVaults() async {
    if (accessToken == null) throw Exception("User not logged in");

    late http.Response response;
    try {
      response = await _authenticatedRequest(
        () => http.get(
          Uri.parse('$authBaseUrl/api/user/vaults/'),
          headers: {
            'Authorization': 'Bearer $accessToken',
            'Content-Type': 'application/json',
          },
        ),
      );
    } catch (e) {
      throw Exception('Failed to fetch vaults: $e');
    }

    if (response.statusCode == 200) {
      final data = json.decode(response.body) as List;
      vaults = data.map((v) => Vault.fromJson(v)).toList();
      notifyListeners();
      return vaults;
    }

    throw Exception('Failed to fetch vaults: ${response.statusCode}');
  }

  Future<void> fetchMFilesUserId() async {
    print('🔍 fetchMFilesUserId called');
    print('   selectedVault: ${selectedVault?.guid}');
    print('   accessToken: ${accessToken != null ? "present" : "null"}');
    print('   userId: $userId');
    print('   mfilesUserId (cached): $mfilesUserId');

    if (mfilesUserId != null) {
      print('   ✅ Using cached mfilesUserId: $mfilesUserId');
      return;
    }

    if (selectedVault == null) {
      print('❌ No vault selected');
      _setError('No vault selected');
      return;
    }

    if (accessToken == null) {
      print('❌ No access token');
      _setError('Not authenticated');
      return;
    }

    try {
      final url = '$baseUrl/api/user/mfiles-profile/$vaultGuidNoBraces';
      print('🌐 Fetching: $url');

      final response = await _authenticatedRequest(
        () => http.get(Uri.parse(url), headers: _authHeadersNoJson),
      );

      print('📡 Response status: ${response.statusCode}');
      print('📡 Response body: ${response.body}');

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        debugPrint('🔐 mfiles-profile response: $data');
        mfilesUserId = (data['id'] as num?)?.toInt();
        isAdmin = data['isAdmin'] as bool? ?? false;
        debugPrint('✅ isAdmin set to: $isAdmin');

        print('✅ mfilesUserId set to: $mfilesUserId');

        await SharedPreferences.getInstance();

        notifyListeners();
        return;
      }

      if (response.statusCode == 404) {
        print('⚠️ User profile not found (404), using fallback mapping');
      } else {
        print(
          '⚠️ Non-200 status (${response.statusCode}), using fallback mapping',
        );
      }

      await _useFallbackMapping();
    } catch (e, stackTrace) {
      print('❌ Exception in fetchMFilesUserId: $e');
      print('   Stack: $stackTrace');
      await _useFallbackMapping();
    }
  }

  Future<void> _useFallbackMapping() async {
    print('🔄 Using fallback mapping');
    print('   userId before: $userId');

    if (userId == null) {
      if (accessToken != null) {
        print('   Attempting emergency JWT decode...');
        userId = _decodeJwtAndGetUserId(accessToken!);
        print('   Emergency decode result: $userId');

        if (userId != null) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setInt('user_id', userId!);
        }
      }
    }

    if (userId == null) {
      print('❌ userId is still null, cannot use fallback');
      _setError('M-Files user not resolved');
      return;
    }

    final vaultIdStr = selectedVault?.vaultId ?? '';
    final fromVaultId = int.tryParse(vaultIdStr);
    mfilesUserId = fromVaultId ?? userId;
    print('✅ mfilesUserId set to (fallback): $mfilesUserId');
    isAdmin = false;
    debugPrint('⚠️ Fallback used — isAdmin defaulting to false');

    final prefs = await SharedPreferences.getInstance();
    if (mfilesUserId != null) {
      await prefs.setInt('mfiles_user_id', mfilesUserId!);
    }

    notifyListeners();
  }

  Future<void> fetchObjectTypes() async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null)
      return;

    _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/MfilesObjects/GetVaultsObjects/$vaultGuidWithBraces/$mfilesUserId',
      );

      final response = await http.get(url, headers: _authHeadersNoJson);

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;
        objectTypes = data.map((e) => VaultObjectType.fromJson(e)).toList();
      } else {
        _setError('Failed to fetch object types: ${response.statusCode}');
      }
    } catch (e) {
      _setError('Error fetching object types: $e');
    } finally {
      _setLoading(false);
    }
  }

  Future<void> fetchObjectClasses(int objectTypeId) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null)
      return;

    if (_classesByObjectType.containsKey(objectTypeId)) {
      _rebuildObjectClassesFromCache();
      return;
    }

    _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/MfilesObjects/GetObjectClasses/$vaultGuidWithBraces/$objectTypeId/$mfilesUserId',
      );

      final response = await http.get(url, headers: _authHeadersNoJson);

      if (response.statusCode == 200) {
        final parsed = ObjectClassesResponse.fromJson(
          json.decode(response.body),
        );
        _classesByObjectType[objectTypeId] = parsed;
        _rebuildObjectClassesFromCache();
      } else {
        _setError('Failed to fetch object classes: ${response.statusCode}');
      }
    } catch (e) {
      _setError('Error fetching object classes: $e');
    } finally {
      _setLoading(false);
    }
  }

  void _rebuildObjectClassesFromCache() {
    final seen = <int>{};
    final result = <ObjectClass>[];
    for (final resp in _classesByObjectType.values) {
      for (final cls in [
        ...resp.unGrouped,
        ...resp.grouped.expand((g) => g.members),
      ]) {
        if (seen.add(cls.id)) result.add(cls);
      }
    }
    objectClasses = result;
  }

  Future<void> fetchClassProperties(int objectTypeId, int classId) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null)
      return;

    final cacheKey = '$objectTypeId-$classId';

    if (_classPropsCache.containsKey(cacheKey)) {
      classProperties = _classPropsCache[cacheKey]!;
      if (kDebugMode) {
        debugPrint(
          '📦 Using cached class properties for $cacheKey (${classProperties.length} props)',
        );
      }
      return;
    }

    _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/MfilesObjects/ClassProps/$vaultGuidWithBraces/$objectTypeId/$classId/$mfilesUserId',
      );

      final response = await http.get(url, headers: _authHeadersNoJson);

      debugPrint(
        '📋 ClassProps raw [${response.statusCode}] (${response.body.length} chars): ${response.body}',
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;

        // Print each prop individually so nothing gets cut off
        debugPrint('📋 Total props from API: ${data.length}');
        for (int i = 0; i < data.length; i++) {
          final p = data[i];
          debugPrint(
            '📋 prop[$i]: id=${p['propId']} title="${p['title']}" '
            'type=${p['propertytype']} required=${p['isRequired']} '
            'hidden=${p['isHidden']} automatic=${p['isAutomatic']}',
          );
        }

        final props = data.map((e) => ClassProperty.fromJson(e)).toList();

        classProperties = props;
        _classPropsCache[cacheKey] = props;

        if (kDebugMode) {
          debugPrint(
            '✅ Fetched and cached class properties for $cacheKey (${props.length} props)',
          );
        }
      } else {
        _setError('Failed to fetch class properties: ${response.statusCode}');
      }
    } catch (e) {
      _setError('Error fetching class properties: $e');
    } finally {
      _setLoading(false);
    }
  }

  // Fetches templates for a specific class in the selected vault.
  Future<List<Map<String, dynamic>>> fetchTemplatesForClass({
    required int classId,
  }) async {
    if (selectedVault == null || accessToken == null) {
      return [];
    }

    try {
      final url = Uri.parse(
        '$baseUrl/api/Templates/GetClassTemplate/$vaultGuidWithBraces/$classId',
      );

      debugPrint('🔍 Fetching templates: $url');

      final response = await _authenticatedRequest(
        () => http.get(url, headers: _authHeadersNoJson),
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;

        // Map the response to a consistent format for the UI.
        return data
            .map((e) {
              return {
                'id': (e['id'] as num?)?.toInt() ?? 0,
                'title': (e['title'] ?? 'Template').toString(),
              };
            })
            .where((t) => t['id'] != 0)
            .toList();
      }

      debugPrint(
        '⚠️ Failed to fetch templates: ${response.statusCode} ${response.body}',
      );
      return [];
    } catch (e) {
      debugPrint('❌ Error fetching templates: $e');
      return [];
    }
  }

  void clearClassPropertiesCache() {
    _classPropsCache.clear();
    if (kDebugMode) {
      debugPrint('🧹 Cleared class properties cache');
    }
  }

  //
  int? resolveObjectTypeAliasFromLoaded(String alias) {
    for (final t in objectTypes) {
      if (t.alias == alias) return t.id;
    }
    return null;
  }

  int? resolveClassAliasFromLoaded(String alias) {
    for (final c in objectClasses) {
      if (c.alias == alias) return c.id;
    }
    return null;
  }

  int? resolveWorkflowAliasFromLoaded(String alias) {
    for (final c in objectClasses) {
      if (c.defaultWorkflow.alias == alias) return c.defaultWorkflow.id;
    }
    return null;
  }

  bool isClassInAnyGroup(int classId) {
    for (final resp in _classesByObjectType.values) {
      for (final group in resp.grouped) {
        if (group.members.any((c) => c.id == classId)) return true;
      }
    }
    return false;
  }

  List<ClassGroup> getClassGroupsForType(int objectTypeId) {
    return _classesByObjectType[objectTypeId]?.grouped ?? [];
  }

  int _searchToken = 0;

  Future<List<ViewObject>> searchVault(String query) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      return [];
    }

    final int token = ++_searchToken;

    _setLoading(true);
    _setError(null);

    try {
      final encodedQuery = Uri.encodeComponent(query);
      final url = Uri.parse(
        '$baseUrl/api/objectinstance/Search/$vaultGuidWithBraces/$encodedQuery/$mfilesUserId',
      );

      final response = await http.get(url, headers: _authHeadersNoJson);

      if (token != _searchToken) return []; // superseded by a newer search

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;
        final results =
            data
                .map((e) => ViewObject.fromJson(e, forUserId: mfilesUserId))
                .toList();

        searchResults = results;
        warmExtensionsForObjects(results);
        warmRelationshipsForObjects(results);
        syncCheckoutStateForObjects(results);
        notifyListeners();

        return results;
      } else {
        _setError('Search failed: ${response.statusCode}');
        return [];
      }
    } catch (e) {
      if (token == _searchToken) _setError('Search error: $e');
      return [];
    } finally {
      if (token == _searchToken) _setLoading(false);
    }
  }

  List<ObjectClass> getUngroupedClassesForType(int objectTypeId) =>
      _classesByObjectType[objectTypeId]?.unGrouped ?? [];

  List<ObjectClass> getAllClasses() {
    final seen = <int>{};
    final result = <ObjectClass>[];
    for (final resp in _classesByObjectType.values) {
      for (final cls in [
        ...resp.unGrouped,
        ...resp.grouped.expand((g) => g.members),
      ]) {
        if (seen.add(cls.id)) result.add(cls);
      }
    }
    return result;
  }

  Future<List<ViewObject>> advancedSearchVault({
    required String query,
    List<int>? objectTypeIds,
    int? classId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      return [];
    }

    final int token = ++_searchToken;

    _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse('$baseUrl/api/objectinstance/AdvancedSearch');

      final body = {
        'searchPhrase': query,
        'vaultGuid': vaultGuidWithBraces,
        'userID': mfilesUserId,
        'objectType':
            (objectTypeIds != null && objectTypeIds.isNotEmpty)
                ? objectTypeIds.join(',')
                : '',
        'classID': classId != null ? '$classId' : '',
      };

      final response = await http.post(
        url,
        headers: _authHeaders,
        body: json.encode(body),
      );

      if (token != _searchToken) return []; // superseded by a newer search

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;
        final results =
            data
                .map((e) => ViewObject.fromJson(e, forUserId: mfilesUserId))
                .toList();

        searchResults = results;
        warmExtensionsForObjects(results);
        warmRelationshipsForObjects(results);
        syncCheckoutStateForObjects(results);
        notifyListeners();

        return results;
      } else {
        _setError('Advanced search failed: ${response.statusCode}');
        return [];
      }
    } catch (e) {
      if (token == _searchToken) _setError('Advanced search error: $e');
      return [];
    } finally {
      if (token == _searchToken) _setLoading(false);
    }
  }

  void clearSearchResults() {
    _searchToken++; // invalidate any in-flight search so it can't repopulate results after clearing
    searchResults = [];
    notifyListeners();
  }

  Future<String?> uploadFile(File file) async {
    _setLoading(true);
    _setError(null);

    try {
      final fileSize = await file.length();
      debugPrint('📤 uploadFile: path=${file.path} sizeBytes=$fileSize');

      final request = http.MultipartRequest(
        'POST',
        Uri.parse(
          '$baseUrl/api/objectinstance/FilesUpload/$vaultGuidWithBraces',
        ),
      );

      request.files.add(
        await http.MultipartFile.fromPath('formFiles', file.path),
      );
      if (accessToken == null) throw Exception('Not logged in');
      request.headers['Authorization'] = 'Bearer $accessToken';

      final response = await request.send();
      final body = await response.stream.bytesToString();

      debugPrint(
        '📥 uploadFile response: status=${response.statusCode} body=$body',
      );

      if (response.statusCode == 200) {
        final decoded = json.decode(body);
        final uploadId =
            (decoded is Map)
                ? (decoded['uploadID'] ??
                    decoded['uploadId'] ??
                    decoded['UploadID'] ??
                    decoded['UploadId'])
                : null;

        if (uploadId == null) {
          debugPrint(
            '⚠️ uploadFile: got 200 but no upload id key matched. '
            'Keys=${decoded is Map ? decoded.keys.toList() : decoded.runtimeType}',
          );
          _setError(
            'Upload succeeded but response had no recognizable upload id: $body',
          );
          return null;
        }

        return uploadId.toString();
      }

      debugPrint('❌ uploadFile failed: ${response.statusCode} $body');
      _setError('File upload failed: ${response.statusCode} $body');
      return null;
    } catch (e, stack) {
      debugPrint('❌ uploadFile EXCEPTION: $e');
      debugPrint('❌ Stack: $stack');
      _setError('Error uploading file: $e');
      return null;
    } finally {
      _setLoading(false);
    }
  }

  Future<List<LookupItem>> fetchLookupItems(int propertyId) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null)
      return [];

    _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/ValuelistInstance/$vaultGuidWithBraces/$propertyId/$mfilesUserId',
      );

      final response = await http.get(url, headers: _authHeadersNoJson);

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;
        return data.map((e) => LookupItem.fromJson(e)).toList();
      }

      _setError('Failed to fetch lookup items: ${response.statusCode}');
      return [];
    } catch (e) {
      _setError('Error fetching lookup items: $e');
      return [];
    } finally {
      _setLoading(false);
    }
  }

  /// Adds a new item to a plain (non-object-type) M-Files value list.
  ///
  ///   POST /api/ValuelistInstance/AddValuelistItem
  ///   body: { vaultGuid, userID, valuelistID, name }
  ///
  /// [valueListId] is the lookup property's `typeId` — for non-object-type
  /// lookups (ClassProperty.objectTypeVL == false) that field holds the
  /// value list's own ID rather than an object type ID. If items end up
  /// in the wrong list during testing, flag it and I'll dig further.
  Future<LookupItem?> addValueListItem({
    required int valueListId,
    required String name,
  }) async {
    if (selectedVault == null || accessToken == null || mfilesUserId == null) {
      _setError('Session not ready');
      return null;
    }

    try {
      final url = Uri.parse('$baseUrl/api/ValuelistInstance/AddValuelistItem');

      final body = {
        'vaultGuid': vaultGuidWithBraces,
        'userID': mfilesUserId,
        'valuelistID': valueListId,
        'name': name,
      };

      if (kDebugMode) {
        debugPrint('🚀 AddValuelistItem URL: $url');
        debugPrint('📦 Body: ${jsonEncode(body)}');
      }

      final resp = await _authenticatedRequest(
        () => http.post(url, headers: _authHeaders, body: jsonEncode(body)),
      );

      if (kDebugMode) {
        debugPrint('📨 AddValuelistItem status: ${resp.statusCode}');
        debugPrint('📨 AddValuelistItem body: ${resp.body}');
      }

      if (resp.statusCode != 200 && resp.statusCode != 201) {
        _setError('Failed to add value: ${resp.statusCode} ${resp.body}');
        return null;
      }

      final decoded = jsonDecode(resp.body);

      if (decoded is List && decoded.isNotEmpty) {
        final item = decoded.first;

        return LookupItem(
          id: item['id'] as int,
          displayValue: item['name'] as String,
        );
      }

      if (decoded is Map<String, dynamic>) {
        final id = decoded['id'];

        if (id is int) {
          return LookupItem(
            id: id,
            displayValue: (decoded['name'] ?? name).toString(),
          );
        }
      }

      _setError('Value added, but response format was unexpected');
      return null;
    } catch (e) {
      _setError('Error adding value: $e');
      return null;
    }
  }

  /// Best-effort parse of the new value list item's ID from
  /// AddValuelistItem's response body. Share a raw response body if this
  /// consistently returns null and I'll tighten the key matching.
  Future<ObjectCreationResult> createObject(
    ObjectCreationRequest request,
  ) async {
    _setLoading(true);
    _setError(null);

    try {
      if (selectedVault == null) {
        return const ObjectCreationResult(success: false);
      }
      if (accessToken == null) {
        return const ObjectCreationResult(success: false);
      }
      if (mfilesUserId == null) {
        return const ObjectCreationResult(success: false);
      }

      final url = Uri.parse('$baseUrl/api/objectinstance/ObjectCreation');

      final body = <String, dynamic>{
        "objectID": request.objectID,
        "classID": request.classID,
        "properties": request.properties.map((p) => p.toJson()).toList(),
        "vaultGuid": vaultGuidWithBraces,
        "userID": mfilesUserId,
      };

      final up = (request.uploadId ?? '').trim();
      if (up.isNotEmpty) body["uploadId"] = up;

      final response = await http.post(
        url,
        headers: _authHeaders,
        body: jsonEncode(body),
      );

      if (response.statusCode == 200 || response.statusCode == 201) {
        final newId = _extractCreatedObjectId(response.body);
        return ObjectCreationResult(success: true, objectId: newId);
      }

      _setError('Server returned ${response.statusCode}: ${response.body}');
      return const ObjectCreationResult(success: false);
    } catch (e) {
      _setError('Error creating object: $e');
      return const ObjectCreationResult(success: false);
    } finally {
      _setLoading(false);
    }
  }

  /// Best-effort parse of the newly created object's ID from
  /// ObjectCreation's response body. Tries the same key variants seen
  /// elsewhere in the backend's responses (see createObjectFromTemplate).
  /// If this consistently returns null on your backend, share a raw
  /// response body and I'll tighten the key matching.
  int? _extractCreatedObjectId(String responseBody) {
    try {
      final decoded = jsonDecode(responseBody);

      if (decoded is num) return decoded.toInt();

      if (decoded is Map) {
        final raw =
            decoded['objID'] ??
            decoded['ObjID'] ??
            decoded['objectId'] ??
            decoded['ObjectId'] ??
            decoded['objectID'] ??
            decoded['ObjectID'] ??
            decoded['id'] ??
            decoded['Id'];
        if (raw != null) {
          return raw is int ? raw : int.tryParse('$raw');
        }
      }
    } catch (e) {
      debugPrint('⚠️ Could not parse created object id: $e');
    }
    return null;
  }

  Future<void> fetchAllViews() async {
    if (accessToken == null) {
      const msg = 'Not logged in (missing accessToken)';
      viewsError = msg;
      _setError(msg);
      return;
    }
    if (selectedVault == null) {
      const msg = 'No vault selected';
      viewsError = msg;
      _setError(msg);
      return;
    }
    if (mfilesUserId == null) {
      const msg = 'M-Files user not resolved';
      viewsError = msg;
      _setError(msg);
      return;
    }

    _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/Views/GetViews/$vaultGuidWithBraces/$mfilesUserId',
      );
      final response = await _authenticatedRequest(
        () => http.get(url, headers: _authHeadersNoJson),
      );

      if (response.statusCode == 200) {
        final decoded = json.decode(response.body);
        if (decoded is Map<String, dynamic>) {
          final common =
              (decoded['commonViews'] ??
                      decoded['CommonViews'] ??
                      decoded['common_views'])
                  as List? ??
              [];
          final other =
              (decoded['otherViews'] ??
                      decoded['OtherViews'] ??
                      decoded['other_views'])
                  as List? ??
              [];
          commonViews = common.map((e) => ViewItem.fromJson(e)).toList();
          otherViews = other.map((e) => ViewItem.fromJson(e)).toList();
          allViews = [...commonViews, ...otherViews];
          viewsError = null;
          notifyListeners();
        } else {
          final msg = 'Unexpected views response shape: ${decoded.runtimeType}';
          viewsError = msg;
          _setError(msg);
        }
      } else {
        final msg =
            'Failed to fetch views: ${response.statusCode} ${response.body}';
        viewsError = msg;
        _setError(msg);
      }
    } catch (e) {
      final msg = 'Error fetching views: $e';
      viewsError = msg;
      _setError(msg);
    } finally {
      _setLoading(false);
    }
  }

  Future<void> fetchRecentObjects({bool background = false}) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null)
      return;
    if (!background) _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/Views/GetRecent/$vaultGuidWithBraces/$mfilesUserId',
      );
      final response = await _authenticatedRequest(
        () => http.get(url, headers: _authHeadersNoJson),
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;

        // ADD THIS DEBUG PRINT
        if (data.isNotEmpty) {
          debugPrint(
            '🚨 RECENT OBJECT RAW PERMISSIONS: ${data.first['userPermission']}',
          );
        }
        //

        final fetched =
            data
                .map(
                  (e) => ViewObject.fromJson(
                    e as Map<String, dynamic>,
                    forUserId: mfilesUserId,
                  ),
                )
                .toList();
        fetched.sort((a, b) {
          final ad =
              a.lastModifiedUtc ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bd =
              b.lastModifiedUtc ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bd.compareTo(ad);
        });
        recentObjects = fetched;
        recentError = null;
        warmExtensionsForObjects(recentObjects);
        warmRelationshipsForObjects(recentObjects);
        syncCheckoutStateForObjects(recentObjects);
        notifyListeners();
      } else {
        final msg = 'Failed to fetch recent objects: ${response.statusCode}';
        recentError = msg;
        if (!background) _setError(msg);
      }
    } catch (e) {
      final msg = 'Error fetching recent objects: $e';
      recentError = msg;
      if (!background) _setError(msg);
    } finally {
      if (!background) _setLoading(false);
    }
  }

  Future<void> fetchAssignedObjects({bool background = false}) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null)
      return;
    if (!background) _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/Views/GetAssigned/$vaultGuidWithBraces/$mfilesUserId',
      );
      final response = await _authenticatedRequest(
        () => http.get(url, headers: _authHeadersNoJson),
      );

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as List;
        assignedObjects =
            data
                .whereType<Map<String, dynamic>>()
                .map((e) => ViewObject.fromJson(e, forUserId: mfilesUserId))
                .toList();
        assignedObjects.sort((a, b) {
          final ad =
              a.lastModifiedUtc ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bd =
              b.lastModifiedUtc ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bd.compareTo(ad);
        });
        assignedError = null;
        warmExtensionsForObjects(assignedObjects);
        warmRelationshipsForObjects(assignedObjects);
        syncCheckoutStateForObjects(assignedObjects);
        notifyListeners();
      } else {
        final msg = 'Failed to fetch assigned objects: ${response.statusCode}';
        assignedError = msg;
        if (!background) _setError(msg);
      }
    } catch (e) {
      final msg = 'Error fetching assigned objects: $e';
      assignedError = msg;
      if (!background) _setError(msg);
    } finally {
      if (!background) _setLoading(false);
    }
  }

  void setActiveTab(String tab) {
    currentTab = tab;
    notifyListeners();
  }

  Future<List<Map<String, dynamic>>> fetchObjectViewProps({
    required int objectId,
    required int objectTypeId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/objectinstance/GetObjectViewProps/'
      '$vaultGuidWithBraces/$objectId/$objectTypeId/$mfilesUserId',
    );

    final resp = await http.get(url, headers: _authHeadersNoJson);

    if (resp.statusCode != 200) {
      // M-Files reports "object/props not resolvable" as a 400 carrying
      // COM error 0x8004000B ("Not found") in the body, not a real
      // server failure — same empty-state class as the 404s we already
      // swallow in fetchObjectFiles / fetchViewPropItems.
      final body = resp.body.toLowerCase();
      final looksLikeNotFound =
          resp.statusCode == 404 ||
          (resp.statusCode == 400 && body.contains('0x8004000b'));

      if (looksLikeNotFound) {
        debugPrint(
          '⚠️ GetObjectViewProps: treating as empty state '
          '(obj=$objectId type=$objectTypeId, status=${resp.statusCode})',
        );
        return <Map<String, dynamic>>[];
      }
      throw Exception(
        'GetObjectViewProps failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);
    if (decoded is List) return decoded.cast<Map<String, dynamic>>();
    if (decoded is Map && decoded['props'] is List) {
      return (decoded['props'] as List).cast<Map<String, dynamic>>();
    }
    if (decoded is Map && decoded['properties'] is List) {
      return (decoded['properties'] as List).cast<Map<String, dynamic>>();
    }

    throw Exception('Unexpected GetObjectViewProps shape: ${resp.body}');
  }

  Future<bool> updateObjectProps({
    required int objectId,
    required int objectTypeId,
    required int classId,
    required List<Map<String, dynamic>> props,
  }) async {
    _setLoading(true);
    _setError(null);

    try {
      if (selectedVault == null) return false;
      if (accessToken == null) return false;
      if (mfilesUserId == null) return false;

      final url = Uri.parse('$baseUrl/api/objectinstance/UpdateObjectProps');

      final body = {
        "objectid": objectId,
        "objectypeid": objectTypeId,
        "classid": classId,
        "props":
            props.map((p) {
              return {
                "id": p["id"],
                "value": (p["value"] ?? "").toString(),
                "datatype": (p["datatype"] ?? "MFDatatypeText")
                    .toString()
                    .replaceAll('MFDataType', 'MFDatatype'),
              };
            }).toList(),
        "vaultGuid": vaultGuidWithBraces,
        "userID": mfilesUserId,
      };

      final resp = await http.put(
        url,
        headers: _authHeaders,
        body: jsonEncode(body),
      );

      debugPrint('UpdateObjectProps status: ${resp.statusCode}');
      debugPrint('UpdateObjectProps response: ${resp.body}');

      if (resp.statusCode == 200 ||
          resp.statusCode == 201 ||
          resp.statusCode == 204) {
        return true;
      }

      _setError(
        _looksLikeCheckedOutConflict(resp)
            ? 'This item is checked out and can\'t be edited right now.'
            : 'Update failed (${resp.statusCode}): ${resp.body}',
      );

      return false;
    } catch (e) {
      _setError('Error updating object props: $e');
      return false;
    } finally {
      _setLoading(false);
    }
  }

  /// Changes the class of an existing object.
  /// This is a metadata-only operation: it preserves the file contents,
  /// version history, and checkout state.
    Future<bool> changeObjectClass({
    required int objectId,
    required int objectTypeId,
    required int oldClassId,
    required int newClassId,
    required List<Map<String, dynamic>> props,
  }) async {
    _setLoading(true);
    _setError(null);

    final wasCheckedOutLocally = isCheckedOutLocally(objectId);
    bool autoCheckedOut = false;

    try {
      if (selectedVault == null || accessToken == null || mfilesUserId == null) {
        return false;
      }

      // 1. M-Files requires the object to be checked out to change class.
      // If it's not already checked out locally, check it out now.
      if (!wasCheckedOutLocally) {
        final checkoutSuccess = await checkoutObject(
          objectId: objectId,
          objectTypeId: objectTypeId,
        );
        
        if (checkoutSuccess) {
          autoCheckedOut = true;
        } else {
          // If checkout fails, it might be a stale local cache or checked out by someone else.
          // We'll try to proceed anyway; if it's checked out by someone else, the class change will fail below.
          debugPrint('⚠️ Checkout failed, attempting class change anyway...');
        }
      }

      final url = Uri.parse('$baseUrl/api/objectinstance/ModifyObjectClass');

      final body = {
        "objectID": objectId,
        "objectTypeID": objectTypeId,
        "oldClassID": oldClassId,
        "newClassID": newClassId,
        "properties":
            props.map((p) {
              return {
                "propId": p["id"],
                "value": (p["value"] ?? "").toString(),
                "propertytype": (p["datatype"] ?? "MFDatatypeText")
                    .toString()
                    .replaceAll('MFDataType', 'MFDatatype'),
                "displayValue": "",
                "propGuid": "",
                "alias": "",
                "propertyName": "",
              };
            }).toList(),
        "vaultGuid": vaultGuidWithBraces, // ✅ camelCase
        "userID": mfilesUserId, // ✅ camelCase
      };

      debugPrint('ModifyObjectClass request: ${jsonEncode(body)}');

      final resp = await http.post(
        url,
        headers: _authHeaders,
        body: jsonEncode(body),
      );

      debugPrint('ModifyObjectClass status: ${resp.statusCode}');
      debugPrint('ModifyObjectClass response: ${resp.body}');

      if (resp.statusCode == 200 ||
          resp.statusCode == 201 ||
          resp.statusCode == 204) {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['objID'] != null) {
          debugPrint('✅ Object class changed. New ObjID: ${decoded['objID']}');
        }
        return true;
      }

      _setError(
        _looksLikeCheckedOutConflict(resp)
            ? 'This item is checked out by someone else and can\'t be modified right now.'
            : 'Class change failed (${resp.statusCode}): ${resp.body}',
      );
      return false;
    } catch (e) {
      _setError('Error modifying object class: $e');
      return false;
    } finally {
      // 2. Clean up: If we auto-checked-out the object, check it back in.
      if (autoCheckedOut) {
        await undoCheckoutObject(
          objectId: objectId,
          objectTypeId: objectTypeId,
        );
      }
      _setLoading(false);
    }
  }

  Future<List<ObjectFile>> fetchObjectFiles({
    required int objectId,
    required int objectTypeId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/objectinstance/GetObjectFiles/'
      '$vaultGuidWithBraces/$objectId/$objectTypeId',
    );

    debugPrint(
      '📦 GetObjectFiles args: objectId=$objectId objectTypeId=$objectTypeId vault=$vaultGuidWithBraces',
    );

    final resp = await _authenticatedRequest(
      () => http.get(url, headers: _authHeadersNoJson),
    );

    if (resp.statusCode == 404) return <ObjectFile>[];

    if (resp.statusCode != 200) {
      throw Exception('GetObjectFiles failed: ${resp.statusCode} ${resp.body}');
    }

    final data = json.decode(resp.body) as List;
    debugPrint('📦 GetObjectFiles raw response: ${resp.body}');
    return data
        .whereType<Map<String, dynamic>>()
        .map((e) => ObjectFile.fromJson(e))
        .toList();
  }

  // ==================== FILE CACHE ====================
  final Map<int, File> _fileCache = {};
  final Set<int> _fileDownloadInFlight = {};

  File? cachedFile(int fileId) => _fileCache[fileId];

  void cacheFile(int fileId, File file) {
    _fileCache[fileId] = file;
  }

  bool isFileDownloadInFlight(int fileId) =>
      _fileDownloadInFlight.contains(fileId);

  void _markFileInFlight(int fileId) => _fileDownloadInFlight.add(fileId);
  void _unmarkFileInFlight(int fileId) => _fileDownloadInFlight.remove(fileId);

  void clearFileCache() {
    _fileCache.clear();
    _fileDownloadInFlight.clear();
  }

  // ==================== VIEW CACHE ====================
  final Map<int, List<ViewContentItem>> _viewCache = {};

  List<ViewContentItem>? cachedView(int viewId) => _viewCache[viewId];

  void _cacheView(int viewId, List<ViewContentItem> items) {
    _viewCache[viewId] = items;
  }

  void clearViewCache() => _viewCache.clear();

  // ==================== FILE EXTENSION CACHE (for icons) ====================

  final Map<int, String> _extByObjectId = {};
  final Set<int> _extInFlight = {};

  String? cachedExtensionForObject(int objectId) => _extByObjectId[objectId];

  String _normalizeExt(String? ext) {
    final e = (ext ?? '').trim().toLowerCase();
    if (e.isEmpty) return '';
    return e.startsWith('.') ? e.substring(1) : e;
  }

  Future<void> ensureExtensionForObject({
    required int objectId,
    required int objectTypeId,
    bool notify = true,
  }) async {
    if (objectId <= 0) return;
    if (_extByObjectId.containsKey(objectId)) return;
    if (_extInFlight.contains(objectId)) return;

    _extInFlight.add(objectId);
    try {
      final files = await fetchObjectFiles(
        objectId: objectId,
        objectTypeId: objectTypeId,
      );
      final ext = files.isNotEmpty ? _normalizeExt(files.first.extension) : '';
      _extByObjectId[objectId] = ext;
    } catch (_) {
      _extByObjectId[objectId] = '';
    } finally {
      _extInFlight.remove(objectId);
      if (notify) notifyListeners();
    }
  }

  void warmExtensionsForItems(List<ViewContentItem> items) {
    for (final it in items) {
      if (!it.isObject) continue;
      if (it.id <= 0) continue;
      if (isMultiFile(
        objectTypeId: it.objectTypeId,
        isSingleFile: it.isSingleFile,
      ))
        continue;
      ensureExtensionForObject(
        objectId: it.id,
        objectTypeId: it.objectTypeId,
        notify: false,
      );
    }
  }

  Future<void> warmExtensionsForObjects(List<ViewObject> objects) async {
    final futures = <Future>[];

    for (final o in objects) {
      if (o.id <= 0) continue;
      if (isMultiFile(
        objectTypeId: o.objectTypeId,
        isSingleFile: o.isSingleFile,
      ))
        continue;
      futures.add(
        ensureExtensionForObject(
          objectId: o.id,
          objectTypeId: o.objectTypeId,
          notify: false,
        ),
      );
    }

    await Future.wait(futures);
    notifyListeners();
  }

  void clearExtensionCache() {
    _extByObjectId.clear();
    _extInFlight.clear();
  }

  // ==================== RELATIONSHIPS PRESENCE CACHE ====================

  final Map<int, bool> _hasRelationshipsCache = {};
  final Set<int> _relInFlight = {};

  static const int _relConcurrency = 4;

  bool? cachedHasRelationships(int objectId) =>
      _hasRelationshipsCache[objectId];

  Future<void> _loadRelationshipsCacheFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys().where((k) => k.startsWith('rel_')).toList();
      for (final key in keys) {
        final id = int.tryParse(key.substring(4));
        if (id != null) {
          _hasRelationshipsCache[id] = prefs.getBool(key) ?? false;
        }
      }
      if (_hasRelationshipsCache.isNotEmpty) {
        notifyListeners();
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('⚠️ Failed to load relationships cache from prefs: $e');
      }
    }
  }

  void _saveRelationshipToPrefs(int objectId, bool hasRel) {
    SharedPreferences.getInstance()
        .then((prefs) {
          prefs.setBool('rel_$objectId', hasRel);
        })
        .catchError((_) {});
  }

  Future<void> _clearRelationshipsCacheFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys().where((k) => k.startsWith('rel_')).toList();
      for (final key in keys) {
        await prefs.remove(key);
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('⚠️ Failed to clear relationships cache from prefs: $e');
      }
    }
  }

  Future<void> ensureRelationshipsPresenceForObject({
    required int objectId,
    required int objectTypeId,
    required int versionId,
    required bool notify,
  }) async {
    if (objectId <= 0) return;
    if (_hasRelationshipsCache.containsKey(objectId)) return;
    if (_relInFlight.contains(objectId)) return;

    _relInFlight.add(objectId);
    try {
      final groups = await fetchLinkedObjects(
        vaultGuid: vaultGuidWithBraces,
        objectTypeId: objectTypeId,
        objectId: objectId,
        versionId: versionId,
        userId: currentUserId,
      );
      final hasRel = groups.any((g) => g.items.isNotEmpty);
      _hasRelationshipsCache[objectId] = hasRel;
      _saveRelationshipToPrefs(objectId, hasRel);
      if (notify) notifyListeners();
    } catch (_) {
      // Don't cache errors — allow a retry on next interaction
    } finally {
      _relInFlight.remove(objectId);
    }
  }

  Future<void> _warmRelationshipsBatch(
    List<({int objectId, int objectTypeId, int versionId})> items,
  ) async {
    final todo =
        items
            .where(
              (it) =>
                  it.objectId > 0 &&
                  !_hasRelationshipsCache.containsKey(it.objectId) &&
                  !_relInFlight.contains(it.objectId),
            )
            .toList();

    if (todo.isEmpty) return;

    for (final it in todo) _relInFlight.add(it.objectId);

    for (int i = 0; i < todo.length; i += _relConcurrency) {
      final chunk = todo.skip(i).take(_relConcurrency).toList();

      final results = await Future.wait(
        chunk.map((it) async {
          try {
            final groups = await fetchLinkedObjects(
              vaultGuid: vaultGuidWithBraces,
              objectTypeId: it.objectTypeId,
              objectId: it.objectId,
              versionId: it.versionId,
              userId: currentUserId,
            );
            return (
              id: it.objectId,
              hasRel: groups.any((g) => g.items.isNotEmpty),
            );
          } catch (_) {
            return (id: it.objectId, hasRel: null);
          }
        }),
      );

      for (final r in results) {
        debugPrint('rel warm: id=${r.id} result=${r.hasRel}');
        _relInFlight.remove(r.id);
        if (r.hasRel == null) continue;
        _hasRelationshipsCache[r.id] = r.hasRel!;
        _saveRelationshipToPrefs(r.id, r.hasRel!);
      }

      notifyListeners();
    }
  }

  Future<void> warmRelationshipsForObjects(List<ViewObject> objects) {
    final batch =
        objects
            .where((o) => o.id > 0)
            .map(
              (o) => (
                objectId: o.id,
                objectTypeId: o.objectTypeId,
                versionId: o.versionId,
              ),
            )
            .toList();
    return _warmRelationshipsBatch(batch);
  }

  void warmRelationshipsForItems(List<ViewContentItem> items) {
    final batch =
        items
            .where((it) => it.isObject && it.id > 0)
            .map(
              (it) => (
                objectId: it.id,
                objectTypeId: it.objectTypeId,
                versionId: it.versionId,
              ),
            )
            .toList();
    _warmRelationshipsBatch(batch); // intentionally not awaited
  }

  void clearRelationshipsCache() {
    _hasRelationshipsCache.clear();
    _relInFlight.clear();
    _clearRelationshipsCacheFromPrefs(); // fire-and-forget
    if (kDebugMode) {
      debugPrint('🧹 Cleared relationships presence cache');
    }
  }

  /// Call immediately after linking a newly created object (e.g. from the
  /// Create & Link flow). M-Files can briefly lag before a just-created
  /// relationship is queryable via LinkedObjects — if we warm-check too
  /// soon we get an empty result and cache "no relationships" permanently.
  /// This drops any such stale cache entry and re-checks after a short
  /// delay to let the backend catch up.
  Future<void> refreshRelationshipsAfterLink({
    required int objectId,
    required int objectTypeId,
    required int versionId,
  }) async {
    _hasRelationshipsCache.remove(objectId);
    _relInFlight.remove(objectId);

    await Future.delayed(const Duration(milliseconds: 1000));

    await ensureRelationshipsPresenceForObject(
      objectId: objectId,
      objectTypeId: objectTypeId,
      versionId: versionId,
      notify: true,
    );
  }

  // ==================== CHECKOUT STATE (local, best-effort) ====================
  // The backend has no endpoint to query checkout status — Checkout/UndoCheckout
  // are the only two operations exposed. We track locally, per-session and
  // persisted, which objects *we* believe we checked out. This can drift from
  // the true M-Files state (e.g. someone else checks it in via desktop client),
  // in which case the next Checkout/UndoCheckout call will simply fail and we
  // surface that error — we never claim to know the authoritative state.

  final Set<int> _checkedOutObjectIds = {};
  final Map<int, int?> _checkoutOwnerIds = {};

  bool isCheckedOutLocally(int objectId) =>
      _checkedOutObjectIds.contains(objectId);

  int? checkoutOwnerId(int objectId) => _checkoutOwnerIds[objectId];

  bool isCheckedOutByMe(int objectId) {
    if (!isCheckedOutLocally(objectId)) return false;
    final owner = _checkoutOwnerIds[objectId];
    // owner == null covers objects we checked out ourselves via
    // checkoutObject(), where we know it's us without needing server echo.
    return owner == null || owner == mfilesUserId;
  }

  Future<void> _loadCheckoutCacheFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys =
          prefs.getKeys().where((k) => k.startsWith('checkout_')).toList();
      for (final key in keys) {
        final id = int.tryParse(key.substring(9));
        if (id != null && (prefs.getBool(key) ?? false)) {
          _checkedOutObjectIds.add(id);
        }
      }
      if (_checkedOutObjectIds.isNotEmpty) notifyListeners();
    } catch (e) {
      if (kDebugMode) {
        debugPrint('⚠️ Failed to load checkout cache from prefs: $e');
      }
    }
  }

  void _saveCheckoutToPrefs(int objectId, bool checkedOut) {
    SharedPreferences.getInstance()
        .then((prefs) {
          if (checkedOut) {
            prefs.setBool('checkout_$objectId', true);
          } else {
            prefs.remove('checkout_$objectId');
          }
        })
        .catchError((_) {});
  }

  Future<void> _clearCheckoutCacheFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys =
          prefs.getKeys().where((k) => k.startsWith('checkout_')).toList();
      for (final key in keys) {
        await prefs.remove(key);
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('⚠️ Failed to clear checkout cache from prefs: $e');
      }
    }
  }

  void clearCheckoutCache() {
    _checkedOutObjectIds.clear();
    _checkoutOwnerIds.clear();
    _clearCheckoutCacheFromPrefs(); // fire-and-forget
    if (kDebugMode) {
      debugPrint('🧹 Cleared local checkout cache');
    }
  }

  /// Reconciles the local checkout cache with server-reported truth. The
  /// backend exposes no standalone "query checkout status" endpoint, but
  /// object payloads DO carry isCheckedOut — so we use that whenever it's
  /// available rather than relying solely on what this app instance
  /// remembers locally. Fixes the badge/button not reflecting checkout
  /// state from a previous session, another device, or the web platform.
  void syncCheckoutStateFromServer(
    int objectId,
    bool isCheckedOutOnServer, {
    int? ownerId,
  }) {
    final trackedLocally = _checkedOutObjectIds.contains(objectId);
    final ownerChanged = _checkoutOwnerIds[objectId] != ownerId;
    if (isCheckedOutOnServer == trackedLocally && !ownerChanged) return;

    if (isCheckedOutOnServer) {
      _checkedOutObjectIds.add(objectId);
      _checkoutOwnerIds[objectId] = ownerId;
    } else {
      _checkedOutObjectIds.remove(objectId);
      _checkoutOwnerIds.remove(objectId);
    }
    _saveCheckoutToPrefs(objectId, isCheckedOutOnServer);
    notifyListeners();
  }

  /// Same, for raw ViewObject lists (View screens).
  void syncCheckoutStateForObjects(List<ViewObject> objects) {
    for (final o in objects) {
      syncCheckoutStateFromServer(
        o.id,
        o.isCheckedOut,
        ownerId: o.checkoutUserId,
      );
    }
  }

  /// Same, for raw ViewContentItem lists (View screens).
  void syncCheckoutStateForItems(List<ViewContentItem> items) {
    for (final it in items) {
      if (it.id <= 0) continue;
      syncCheckoutStateFromServer(
        it.id,
        it.isCheckedOut,
        ownerId: it.checkoutUserId,
      );
    }
  }

  // ==================== DOWNLOAD / BASE64 FLEX ====================

  Object? _pickAnyKeyCI(Map m, String key) {
    final target = key.trim().toLowerCase();
    for (final k in m.keys) {
      final norm = k.toString().trim().toLowerCase();
      if (norm == target) return m[k];
    }
    return null;
  }

  String? _extractStringByKeysCI(Map m, List<String> keys) {
    for (final k in keys) {
      final v = _pickAnyKeyCI(m, k);
      if (v is String && v.trim().isNotEmpty) return v;
    }
    return null;
  }

  String? _deepFindBase64(dynamic node) {
    if (node is String) {
      final s = node.trim();
      final looks =
          s.length > 100 && RegExp(r'^[A-Za-z0-9+/=\s]+$').hasMatch(s);
      return looks ? s : null;
    }
    if (node is List) {
      for (final x in node) {
        final found = _deepFindBase64(x);
        if (found != null) return found;
      }
    }
    if (node is Map) {
      for (final e in node.entries) {
        if (e.key is String &&
            (e.key as String).trim().toLowerCase() == 'base64') {
          final found = _deepFindBase64(e.value);
          if (found != null) return found;
        }
      }
      for (final e in node.entries) {
        final found = _deepFindBase64(e.value);
        if (found != null) return found;
      }
    }
    return null;
  }

  bool _looksLikeJson(List<int> bytes) {
    int i = 0;
    while (i < bytes.length) {
      final b = bytes[i];
      if (b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09) {
        i++;
        continue;
      }
      return b == 0x7B || b == 0x5B;
    }
    return false;
  }

  Future<({List<int> bytes, String? contentType})>
  downloadFileBytesWithFallback({
    required int displayObjectId,
    required int classId,
    required int fileId,
    required String reportGuid,
    required String expectedExtension,
  }) async {
    if (selectedVault == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/objectinstance/DownloadOtherFiles',
    ).replace(
      queryParameters: {
        'ObjectId': displayObjectId.toString(),
        'VaultGuid': vaultGuidWithBraces,
        'fileID': fileId.toString(),
        'ClassId': classId.toString(),
      },
    );

    debugPrint('📥 Downloading file from: $url');

    try {
      final response = await http.get(url, headers: _authHeadersNoJson);

      debugPrint('📡 Response status: ${response.statusCode}');
      debugPrint('📡 Content-Type: ${response.headers['content-type']}');
      debugPrint('📡 Content-Length: ${response.headers['content-length']}');

      if (response.statusCode == 200) {
        final contentType = response.headers['content-type'];
        final bytes = response.bodyBytes;

        String headAscii(List<int> b) {
          final take = b.length > 32 ? b.sublist(0, 32) : b;
          return String.fromCharCodes(
            take.map((x) => (x >= 32 && x <= 126) ? x : 46),
          );
        }

        bool looksPdf(List<int> b) =>
            b.length >= 4 &&
            b[0] == 0x25 &&
            b[1] == 0x50 &&
            b[2] == 0x44 &&
            b[3] == 0x46;

        bool looksZip(List<int> b) =>
            b.length >= 2 && b[0] == 0x50 && b[1] == 0x4B;

        debugPrint('🔎 HEAD(ASCII): ${headAscii(bytes)}');

        bool looksJson(List<int> b) {
          int i = 0;
          while (i < b.length) {
            final x = b[i];
            if (x == 0x20 || x == 0x0A || x == 0x0D || x == 0x09) {
              i++;
              continue;
            }
            return x == 0x7B || x == 0x5B;
          }
          return false;
        }

        final head = headAscii(bytes).toLowerCase();

        if (looksJson(bytes)) {
          final body = utf8.decode(bytes);
          throw Exception(
            'Server returned JSON instead of file. '
            'HEAD=${headAscii(bytes)} '
            'BODY=${body.substring(0, body.length > 200 ? 200 : body.length)}',
          );
        }

        if (head.contains('<!doctype') || head.contains('<html')) {
          throw Exception(
            'Server returned HTML instead of file. HEAD=${headAscii(bytes)}',
          );
        }

        final exp = expectedExtension.trim().toLowerCase().replaceFirst(
          '.',
          '',
        );

        if (contentType?.contains('text') == true) {
          final body = utf8.decode(bytes);
          if (body.contains('not been committed')) {
            throw Exception(
              'File not committed. Please check in the file in M-Files first.',
            );
          }
          if (body.contains('Could not find')) {
            throw Exception('File signature error. File may be corrupted.');
          }
          throw Exception(
            'Server error: ${body.substring(0, body.length > 200 ? 200 : body.length)}',
          );
        }

        if (exp == 'pdf' && !looksPdf(bytes)) {
          throw Exception(
            'Expected PDF but downloaded content is not PDF. HEAD=${headAscii(bytes)}',
          );
        }
        if (['docx', 'xlsx', 'pptx'].contains(exp) && !looksZip(bytes)) {
          throw Exception(
            'Expected Office zip ($exp) but downloaded content is not ZIP. HEAD=${headAscii(bytes)}',
          );
        }

        debugPrint(
          '🔎 looksPdf=${looksPdf(bytes)} looksZip=${looksZip(bytes)} bytes=${bytes.length}',
        );
        debugPrint('✅ Downloaded ${bytes.length} bytes');

        return (bytes: bytes, contentType: contentType);
      }

      debugPrint('❌ 400 response body: ${response.body}');
      throw Exception('Download failed: ${response.statusCode}');
    } catch (e) {
      debugPrint('❌ Download error: $e');
      rethrow;
    }
  }

  String _safeFilename(String title, String extension, int fileId) {
    final ext = extension.trim().toLowerCase().replaceFirst('.', '');
    var base = title.trim().isEmpty ? 'file_$fileId' : title.trim();
    base = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    if (ext.isEmpty) return base;
    if (base.toLowerCase().endsWith('.$ext')) return base;
    return '$base.$ext';
  }

  Future<String> downloadAndOpenFile({
    required int displayObjectId,
    required int classId,
    required int fileId,
    required String fileTitle,
    required String extension,
    required String reportGuid,
  }) async {
    final result = await downloadFileBytesWithFallback(
      displayObjectId: displayObjectId,
      classId: classId,
      fileId: fileId,
      reportGuid: reportGuid,
      expectedExtension: extension,
    );

    final filename = _safeFilename(fileTitle, extension, fileId);
    final dir = await getTemporaryDirectory();
    final filePath = '${dir.path}/$filename';

    final file = File(filePath);
    await file.writeAsBytes(result.bytes, flush: true);

    final opened = await OpenFilex.open(filePath);
    if (opened.type != ResultType.done) {
      throw Exception(opened.message);
    }

    return filePath;
  }

  Future<String> downloadAndSaveFile({
    required int displayObjectId,
    required int classId,
    required int fileId,
    required String fileTitle,
    required String extension,
    required String reportGuid,
  }) async {
    final result = await downloadFileBytesWithFallback(
      displayObjectId: displayObjectId,
      classId: classId,
      fileId: fileId,
      reportGuid: reportGuid,
      expectedExtension: extension,
    );

    final filename = _safeFilename(fileTitle, extension, fileId);

    final saved = await PublicFileSaver().saveBytes(
      bytes: Uint8List.fromList(result.bytes),
      fileName: filename,
      mimeType: result.contentType ?? 'application/octet-stream',
    );

    if (saved == null || !saved.isSuccess) {
      throw Exception('Failed to save file to Downloads');
    }

    debugPrint('✅ File saved to Downloads: ${saved.fileName}');
    debugPrint('📁 URI: ${saved.uri}');
    debugPrint('📁 Path: ${saved.path}');

    // Android 10+ returns a content:// URI rather than a filesystem path.
    return saved.uri ?? saved.path ?? filename;
  }

  // ==================== CONVERT TO PDF ====================

  Future<Map<String, dynamic>> convertToPdf({
    required int objectId,
    required int classId,
    required int fileId,
    bool overWriteOriginal = false,
    bool separateFile = true,
  }) async {
    if (selectedVault == null || accessToken == null || mfilesUserId == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse('$baseUrl/api/objectinstance/ConvertToPdf');

    final body = {
      "vaultGuid": vaultGuidWithBraces,
      "objectId": objectId,
      "classId": classId,
      "fileID": fileId,
      "overWriteOriginal": overWriteOriginal,
      "separateFile": separateFile,
      "userID": mfilesUserId,
    };

    final resp = await http.post(
      url,
      headers: _authHeaders,
      body: jsonEncode(body),
    );

    if (resp.statusCode != 200 && resp.statusCode != 201) {
      throw Exception('ConvertToPdf failed: ${resp.statusCode} ${resp.body}');
    }

    // API may return a plain success string instead of JSON
    final raw = resp.body.trim();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // Not JSON — check if it's a plain success message
      final lower = raw.toLowerCase();
      if (lower.contains('success') ||
          lower.contains('replaced') ||
          lower.contains('converted')) {
        return {'success': true};
      }
    }

    throw Exception('ConvertToPdf unexpected response: ${resp.body}');
  }

  int extractPdfFileId(Map<String, dynamic> m) {
    int? asInt(dynamic v) {
      if (v is int) return v;
      if (v is num) return v.toInt();
      return int.tryParse('${v ?? ''}');
    }

    final candidates = [
      m['pdfFileId'],
      m['PdfFileId'],
      m['newFileId'],
      m['fileId'],
      m['fileID'],
      m['convertedFileId'],
      m['ConvertedFileId'],
      (m['data'] is Map ? (m['data'] as Map)['fileId'] : null),
      (m['result'] is Map ? (m['result'] as Map)['fileId'] : null),
    ];

    for (final c in candidates) {
      final id = asInt(c);
      if (id != null && id > 0) return id;
    }

    throw Exception(
      'Could not find pdf fileId in ConvertToPdf response. Keys=${m.keys.toList()}',
    );
  }

  // -------------------- Deleted / Reports --------------------

  Future<void> fetchDeletedObjects({bool background = false}) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null)
      return;

    if (!background) _setLoading(true);
    _setError(null);

    try {
      final url = Uri.parse(
        '$baseUrl/api/ObjectDeletion/GetDeletedObject/$vaultGuidWithBraces/$mfilesUserId',
      );

      final resp = await _authenticatedRequest(
        () => http.get(url, headers: _authHeadersNoJson),
      );

      if (resp.statusCode == 200) {
        final data = json.decode(resp.body) as List;
        deletedObjects =
            data
                .whereType<Map<String, dynamic>>()
                .map((e) => ViewObject.fromJson(e, forUserId: mfilesUserId))
                .toList();
        deletedObjects.sort((a, b) {
          final ad =
              a.lastModifiedUtc ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bd =
              b.lastModifiedUtc ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bd.compareTo(ad);
        });
        deletedError = null;
        warmExtensionsForObjects(deletedObjects);
        warmRelationshipsForObjects(deletedObjects);
        syncCheckoutStateForObjects(deletedObjects);
        notifyListeners();
        return;
      }

      final msg =
          'Failed to fetch deleted objects: ${resp.statusCode} ${resp.body}';
      deletedError = msg;
      if (!background) _setError(msg);
    } catch (e) {
      final msg = 'Error fetching deleted objects: $e';
      deletedError = msg;
      if (!background) _setError(msg);
    } finally {
      if (!background) _setLoading(false);
    }
  }

  Future<void> fetchReportObjects() async {
    reportObjects = [];
    warmExtensionsForObjects(reportObjects);
    notifyListeners();
  }

  // -------------------- View details --------------------
  Future<List<ViewContentItem>> fetchObjectsInViewRaw(int viewId) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse('$baseUrl/api/Views/GetObjectsInView').replace(
      queryParameters: {
        'vaultGuid': vaultGuidWithBraces,
        'viewId': viewId.toString(),
        'userID': mfilesUserId.toString(),
      },
    );

    debugPrint("VIEW FETCH URL: $url");

    final resp = await http.get(url, headers: _authHeadersNoJson);

    if (resp.statusCode != 200) {
      throw Exception(
        'GetObjectsInView failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);

    final List list =
        decoded is List
            ? decoded
            : (decoded is Map && decoded['items'] is List)
            ? decoded['items'] as List
            : (decoded is Map && decoded['data'] is List)
            ? decoded['data'] as List
            : <dynamic>[];

    final items =
        list
            .whereType<Map<String, dynamic>>()
            .map((e) => ViewContentItem.fromJson(e, forUserId: mfilesUserId))
            .toList();

    warmExtensionsForItems(items);
    warmRelationshipsForItems(items);

    _cacheView(viewId, items);
    return items;
  }

  Future<List<ViewContentItem>> fetchViewPropItems({
    required int viewId,
    required List<GroupFilter> filters,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse('$baseUrl/api/Views/GetViewPropObjects');

    final body = {
      "viewId": viewId,
      "userID": mfilesUserId,
      "vaultGuid": vaultGuidWithBraces,
      "properties": filters.map((f) => f.toJson()).toList(),
    };

    if (kDebugMode) {
      debugPrint('🚀 GetViewPropObjects URL: $url');
      debugPrint('📦 Body: ${jsonEncode(body)}');
    }

    final resp = await http.post(
      url,
      headers: _authHeaders,
      body: jsonEncode(body),
    );

    if (kDebugMode) {
      debugPrint('📨 Status: ${resp.statusCode}');
      debugPrint('📨 Body: ${resp.body}');
    }

    if (resp.statusCode == 404) return <ViewContentItem>[];

    if (resp.statusCode != 200) {
      throw Exception(
        'GetViewPropObjects failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);
    if (decoded is! List) return <ViewContentItem>[];

    final items =
        decoded
            .whereType<Map<String, dynamic>>()
            .map((e) => ViewContentItem.fromJson(e, forUserId: mfilesUserId))
            .toList();
    warmRelationshipsForItems(items);
    syncCheckoutStateForItems(items);
    return items;
  }

  // -------------------- Comments --------------------

  Future<List<ObjectComment>> fetchComments({
    required int objectId,
    required int objectTypeId,
    required String vaultGuid,
  }) async {
    error = null;

    final uri = Uri.parse('$baseUrl/api/Comments').replace(
      queryParameters: {
        'objectId': objectId.toString(),
        'objectTypeId': objectTypeId.toString(),
        'vaultGuid': vaultGuid,
      },
    );

    final res = await http.get(
      uri,
      headers: {
        'accept': '*/*',
        if (accessToken != null) 'Authorization': 'Bearer $accessToken',
      },
    );

    if (res.statusCode < 200 || res.statusCode >= 300) {
      error = 'HTTP ${res.statusCode}: ${res.body}';
      throw Exception(error);
    }

    final data = jsonDecode(res.body);
    if (data is! List) return [];

    return data
        .whereType<Map<String, dynamic>>()
        .map(ObjectComment.fromJson)
        .toList();
  }

  Future<bool> postComment({
    required String comment,
    required int objectId,
    required int objectTypeId,
    required String vaultGuid,
  }) async {
    error = null;

    final uri = Uri.parse('$baseUrl/api/Comments');

    final displayName =
        (fullname?.trim().isNotEmpty == true ? fullname! : username ?? '')
            .trim();
    final prefixedComment =
        displayName.isNotEmpty ? '$displayName : $comment' : comment;

    final payload = {
      "comment": prefixedComment,
      "objectId": objectId,
      "vaultGuid": vaultGuid,
      "objectTypeId": objectTypeId,
      "userID": (mfilesUserId ?? userId ?? 0),
    };

    final res = await http.post(
      uri,
      headers: {
        'accept': '*/*',
        'content-type': 'application/json',
        if (accessToken != null) 'Authorization': 'Bearer $accessToken',
      },
      body: jsonEncode(payload),
    );

    if (res.statusCode < 200 || res.statusCode >= 300) {
      error =
          _looksLikeCheckedOutConflict(res)
              ? 'This item is checked out and can\'t be edited right now.'
              : 'HTTP ${res.statusCode}: ${res.body}';
      return false;
    }

    return true;
  }

  // ==================== CHECKOUT / UNDO CHECKOUT ====================

  /// Checks out an object so only the current user can edit it.
  ///
  ///   POST /api/ObjectCheckout/Checkout
  ///   body: { objecttypeid, objectid, vaultGuid, userID }
  ///
  /// On success, the object is marked checked-out in the LOCAL cache only —
  /// see the note above [_checkedOutObjectIds]. Response body is plain text
  /// ("Object successfully checked out"), not JSON, so we only check the
  /// status code.
  Future<bool> checkoutObject({
    required int objectId,
    required int objectTypeId,
  }) async {
    if (selectedVault == null || accessToken == null || mfilesUserId == null) {
      _setError('Session not ready');
      return false;
    }

    try {
      final url = Uri.parse('$baseUrl/api/ObjectCheckout/Checkout');

      final body = {
        "objecttypeid": objectTypeId,
        "objectid": objectId,
        "vaultGuid": vaultGuidWithBraces,
        "userID": mfilesUserId,
      };

      if (kDebugMode) {
        debugPrint('🚀 Checkout URL: $url');
        debugPrint('📦 Body: ${jsonEncode(body)}');
      }

      final resp = await _authenticatedRequest(
        () => http.post(url, headers: _authHeaders, body: jsonEncode(body)),
      );

      if (kDebugMode) {
        debugPrint('📨 Checkout status: ${resp.statusCode}');
        debugPrint('📨 Checkout body: ${resp.body}');
      }

      if (resp.statusCode == 200 || resp.statusCode == 201) {
        _checkedOutObjectIds.add(objectId);
        _checkoutOwnerIds[objectId] = mfilesUserId;
        _saveCheckoutToPrefs(objectId, true);
        notifyListeners();
        return true;
      }

      _setError('Checkout failed: ${resp.statusCode} ${resp.body}');
      return false;
    } catch (e) {
      _setError('Error checking out object: $e');
      return false;
    }
  }

  /// Undoes a checkout, releasing the lock on the object.
  ///
  ///   POST /api/ObjectCheckout/UndoCheckout
  ///   body: { objecttypeid, objectid, vaultGuid, userID }
  ///
  /// Response body is plain text ("Object has been checked in"), not JSON.
  Future<bool> undoCheckoutObject({
    required int objectId,
    required int objectTypeId,
  }) async {
    if (selectedVault == null || accessToken == null || mfilesUserId == null) {
      _setError('Session not ready');
      return false;
    }

    try {
      final url = Uri.parse('$baseUrl/api/ObjectCheckout/UndoCheckout');

      final body = {
        "objecttypeid": objectTypeId,
        "objectid": objectId,
        "vaultGuid": vaultGuidWithBraces,
        "userID": mfilesUserId,
      };

      if (kDebugMode) {
        debugPrint('🚀 UndoCheckout URL: $url');
        debugPrint('📦 Body: ${jsonEncode(body)}');
      }

      final resp = await _authenticatedRequest(
        () => http.post(url, headers: _authHeaders, body: jsonEncode(body)),
      );

      if (kDebugMode) {
        debugPrint('📨 UndoCheckout status: ${resp.statusCode}');
        debugPrint('📨 UndoCheckout body: ${resp.body}');
      }

      if (resp.statusCode == 200 || resp.statusCode == 201) {
        _checkedOutObjectIds.remove(objectId);
        _checkoutOwnerIds.remove(objectId);
        _saveCheckoutToPrefs(objectId, false);
        notifyListeners();
        return true;
      }

      _setError(
        _looksLikeCheckoutVersionConflict(resp)
            ? 'Couldn\'t check in this item. Refresh and try again.'
            : 'Undo checkout failed: ${resp.statusCode} ${resp.body}',
      );

      return false;
    } catch (e) {
      _setError('Error undoing checkout: $e');
      return false;
    }
  }

  // -------------------- Delete & Undelete object --------------------

  Future<bool> deleteObject({
    required int objectId,
    required int classId,
    bool? isCheckedOut,
  }) async {
    _setLoading(true);
    _setError(null);

    try {
      if (selectedVault == null) return false;
      if (accessToken == null) return false;
      if (mfilesUserId == null) return false;

      // A checked-out object must never be deleted.
      //
      // Use the server-reported state supplied by the caller when available,
      // while also checking our local checkout cache. The local cache is
      // synchronized from object payloads whenever objects are loaded.
      final checkedOut = isCheckedOut == true || isCheckedOutLocally(objectId);

      if (checkedOut) {
        _setError(
          'Checked-out objects cannot be deleted. '
          'Check in the object first.',
        );
        return false;
      }

      final url = Uri.parse('$baseUrl/api/ObjectDeletion/DeleteObject');

      final body = {
        "vaultGuid": vaultGuidWithBraces,
        "objectId": objectId,
        "classId": classId,
        "userID": mfilesUserId,
      };

      final resp = await http.post(
        url,
        headers: _authHeaders,
        body: jsonEncode(body),
      );

      if (resp.statusCode == 200 ||
          resp.statusCode == 201 ||
          resp.statusCode == 204) {
        return true;
      }

      _setError('Server returned ${resp.statusCode}: ${resp.body}');
      return false;
    } catch (e) {
      _setError('Error deleting object: $e');
      return false;
    } finally {
      _setLoading(false);
    }
  }

  Future<bool> unDeleteObject({
    required int objectId,
    required int classId,
  }) async {
    _setLoading(true);
    _setError(null);

    try {
      if (selectedVault == null) return false;
      if (accessToken == null) return false;
      if (mfilesUserId == null) return false;

      final url = Uri.parse('$baseUrl/api/ObjectDeletion/UnDeleteObject');

      final body = {
        "vaultGuid": vaultGuidWithBraces,
        "objectId": objectId,
        "classId": classId,
        "userID": mfilesUserId,
      };

      final resp = await http.post(
        url,
        headers: _authHeaders,
        body: jsonEncode(body),
      );

      if (resp.statusCode == 200 ||
          resp.statusCode == 201 ||
          resp.statusCode == 204)
        return true;

      _setError('Server returned ${resp.statusCode}: ${resp.body}');
      return false;
    } catch (e) {
      _setError('Error restoring object: $e');
      return false;
    } finally {
      _setLoading(false);
    }
  }

  // ==================== WORKFLOWS ====================

  Future<WorkflowInfo?> getObjectWorkflowState({
    required int objectTypeId,
    required int objectId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/WorkflowsInstance/GetObjectworkflowstate',
    );

    final body = {
      "vaultGuid": vaultGuidWithBraces,
      "objectTypeId": objectTypeId,
      "objectId": objectId,
      "userID": mfilesUserId,
    };

    final resp = await http.post(
      url,
      headers: _authHeaders,
      body: jsonEncode(body),
    );

    if (resp.statusCode == 404) return null;

    if (resp.statusCode != 200) {
      throw Exception(
        'GetObjectworkflowstate failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);
    if (decoded is! Map<String, dynamic>) return null;

    return WorkflowInfo.fromJson(decoded);
  }

  Future<List<WorkflowStateOption>> getObjectWorkflowAllStates({
    required int objectTypeId,
    required int objectId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/WorkflowsInstance/GetObjectworkflowAllstates',
    );

    final body = {
      "vaultGuid": vaultGuidWithBraces,
      "objectTypeId": objectTypeId,
      "objectId": objectId,
      "userID": mfilesUserId,
    };

    final resp = await http.post(
      url,
      headers: _authHeaders,
      body: jsonEncode(body),
    );

    if (resp.statusCode != 200) {
      throw Exception(
        'GetObjectworkflowAllstates failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);
    if (decoded is! List) return <WorkflowStateOption>[];

    return decoded
        .whereType<Map<String, dynamic>>()
        .map(WorkflowStateOption.fromJson)
        .toList();
  }

  Future<bool> setObjectWorkflowState({
    required int objectTypeId,
    required int objectId,
    required int workflowId,
    required int stateId,
  }) async {
    _setLoading(true);
    _setError(null);

    try {
      if (selectedVault == null) return false;
      if (accessToken == null) return false;
      if (mfilesUserId == null) return false;

      final url = Uri.parse(
        '$baseUrl/api/WorkflowsInstance/SetObjectWorkflowstate',
      );

      final body = {
        "vaultGuid": vaultGuidWithBraces,
        "objectTypeId": objectTypeId,
        "objectId": objectId,
        "stateId": stateId,
        "workflowId": workflowId,
        "userID": mfilesUserId,
      };

      if (kDebugMode) {
        debugPrint('🚀 SetObjectWorkflowstate URL: $url');
        debugPrint('📦 Body: ${jsonEncode(body)}');
      }

      final resp = await http.post(
        url,
        headers: _authHeaders,
        body: jsonEncode(body),
      );

      if (resp.statusCode == 200 ||
          resp.statusCode == 201 ||
          resp.statusCode == 204)
        return true;

      _setError(resp.body.isNotEmpty ? resp.body : 'HTTP ${resp.statusCode}');

      if (kDebugMode) {
        debugPrint('📨 Status: ${resp.statusCode}');
        debugPrint('📨 Body: ${resp.body}');
      }

      return false;
    } catch (e) {
      _setError('Error setting workflow state: $e');
      return false;
    } finally {
      _setLoading(false);
    }
  }

  Future<List<WorkflowOption>> fetchWorkflowsForObjectTypeClass({
    required int objectTypeId,
    required int classTypeId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/WorkflowsInstance/GetVaultsObjectClassTypeWorkflows/'
      '$vaultGuidWithBraces/$mfilesUserId/$objectTypeId/$classTypeId',
    );

    final resp = await http.get(url, headers: _authHeadersNoJson);

    if (resp.statusCode == 404) {
      // No workflows configured for this object type/class — not an error.
      return <WorkflowOption>[];
    }

    if (resp.statusCode != 200) {
      throw Exception(
        'GetVaultsObjectClassTypeWorkflows failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);
    if (decoded is! List) return <WorkflowOption>[];

    return decoded
        .whereType<Map<String, dynamic>>()
        .map(WorkflowOption.fromJson)
        .where((w) => w.id > 0 && w.title.trim().isNotEmpty)
        .toList();
  }

  Future<List<WorkflowOption>> fetchVaultWorkflows() async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/WorkflowsInstance/GetVaultsWorkflows/$vaultGuidWithBraces/$mfilesUserId',
    );

    final resp = await http.get(url, headers: _authHeadersNoJson);

    if (resp.statusCode != 200) {
      throw Exception(
        'GetVaultsWorkflows failed: ${resp.statusCode} ${resp.body}',
      );
    }
    final decoded = json.decode(resp.body);
    if (decoded is! List) return <WorkflowOption>[];

    return decoded
        .whereType<Map<String, dynamic>>()
        .map(WorkflowOption.fromJson)
        .where((w) => w.id > 0 && w.title.trim().isNotEmpty)
        .toList();
  }

  List<VaultWorkflowDefinition>? _vaultWorkflowsCache;

  Future<List<VaultWorkflowDefinition>> fetchVaultWorkflowDefinitions({
    bool forceRefresh = false,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    if (!forceRefresh && _vaultWorkflowsCache != null) {
      return _vaultWorkflowsCache!;
    }

    final url = Uri.parse(
      '$baseUrl/api/WorkflowsInstance/GetVaultsWorkflows/$vaultGuidWithBraces/$mfilesUserId',
    );

    final resp = await _authenticatedRequest(
      () => http.get(url, headers: _authHeadersNoJson),
    );

    if (resp.statusCode != 200) {
      throw Exception(
        'GetVaultsWorkflows (definitions) failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);
    if (decoded is! List) return <VaultWorkflowDefinition>[];

    final list =
        decoded
            .whereType<Map<String, dynamic>>()
            .map(VaultWorkflowDefinition.fromJson)
            .toList();

    _vaultWorkflowsCache = list;
    return list;
  }

  Future<WorkflowDefinition> fetchWorkflowDefinition(int workflowId) async {
    final url = Uri.parse(
      '$baseUrl/api/WorkflowsInstance/GetWorkflowDefinition/'
      '$vaultGuidWithBraces/$workflowId/$mfilesUserId',
    );

    final resp = await http.get(url, headers: _authHeadersNoJson);

    if (resp.statusCode != 200) {
      throw Exception('Failed to fetch workflow definition: ${resp.body}');
    }

    return WorkflowDefinition.fromJson(json.decode(resp.body));
  }

  Future<List<LinkedObjectsGroup>> fetchLinkedObjects({
    required String vaultGuid,
    required int objectTypeId,
    required int objectId,
    required int versionId,
    required int userId,
  }) async {
    final uri = Uri.parse(
      '$baseUrl/api/objectinstance/LinkedObjects/$vaultGuid/$objectTypeId/$objectId/$versionId/$userId',
    );

    final res = await _authenticatedRequest(
      () => http.get(uri, headers: _authHeadersNoJson),
    );

    if (res.statusCode == 404 || res.statusCode == 204) {
      return <LinkedObjectsGroup>[];
    }

    if (res.statusCode != 200) {
      throw Exception('LinkedObjects failed ${res.statusCode}: ${res.body}');
    }

    if (res.body.trim().isEmpty) return <LinkedObjectsGroup>[];

    final decoded = jsonDecode(res.body);

    final List list =
        decoded is List
            ? decoded
            : (decoded is Map && decoded['items'] is List)
            ? decoded['items'] as List
            : <dynamic>[];

    return list
        .whereType<Map<String, dynamic>>()
        .map(LinkedObjectsGroup.fromJson)
        .toList();
  }

  bool isMultiFile({required int objectTypeId, required bool isSingleFile}) {
    return objectTypeId == 0 && !isSingleFile;
  }

  // ==================== ICON RESOLUTION ====================

  bool isDocumentObjectType(int objectTypeId) {
    final t = objectTypes.firstWhere(
      (x) => x.id == objectTypeId,
      orElse:
          () => VaultObjectType(
            id: 0,
            displayName: '',
            isDocument: false,
            name: '',
            alias: '',
          ),
    );
    return t.isDocument;
  }

  bool isDocumentViewObject(ViewObject obj) {
    if (isMultiFile(
      objectTypeId: obj.objectTypeId,
      isSingleFile: obj.isSingleFile,
    )) {
      return false;
    }
    return isDocumentObjectType(obj.objectTypeId);
  }

  bool isDocumentContentItem(ViewContentItem item) {
    if (!item.isObject) return false;
    if (isMultiFile(
      objectTypeId: item.objectTypeId,
      isSingleFile: item.isSingleFile,
    )) {
      return false;
    }
    return isDocumentObjectType(item.objectTypeId);
  }

  IconData iconForViewObject(ViewObject obj) {
    if (!isDocumentViewObject(obj)) {
      return FileIconResolver.iconForObjectType(obj.objectTypeId);
    }

    final ext = cachedExtensionForObject(obj.id);
    if (ext != null && ext.trim().isNotEmpty) {
      return FileIconResolver.iconForExtension(ext);
    }
    return FileIconResolver.unknownIcon;
  }

  IconData iconForContentItem(ViewContentItem item) {
    if (!item.isObject)
      return FileIconResolver.iconForObjectType(item.objectTypeId);
    if (!isDocumentContentItem(item)) {
      return FileIconResolver.iconForObjectType(item.objectTypeId);
    }

    final ext = cachedExtensionForObject(item.id);
    if (ext != null && ext.trim().isNotEmpty) {
      return FileIconResolver.iconForExtension(ext);
    }
    return FileIconResolver.unknownIcon;
  }

  // Add near the two methods above — used where only a VaultObjectType
  // is available (e.g. the Create bottom sheet), not a full ViewObject.
  IconData iconForObjectTypeId(int objectTypeId) =>
      FileIconResolver.iconForObjectType(objectTypeId);

  // ==================== VAULT SELECTION PERSISTENCE ====================

  Future<void> saveSelectedVault(Vault v) async {
    selectedVault = v;
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString('selectedVaultGuid', v.guid);
    await prefs.setString('selectedVaultName', v.name);
    await prefs.setString('selectedVaultId', v.vaultId);

    mfilesUserId = null;
    isAdmin = false;
    await prefs.remove('mfiles_user_id');

    recentObjects = [];
    assignedObjects = [];
    deletedObjects = [];
    reportObjects = [];
    allViews = [];
    commonViews = [];
    otherViews = [];
    objectTypes = [];
    searchResults = [];

    // ── Clear stale per-tab errors so they don't leak into the new vault ──
    viewsError = null;
    recentError = null;
    assignedError = null;
    deletedError = null;

    clearClassPropertiesCache();
    clearExtensionCache();
    clearRelationshipsCache();
    _vaultWorkflowsCache = null;

    clearFileCache();
    clearViewCache();

    _classesByObjectType.clear();
    objectClasses.clear();

    notifyListeners();
  }

  Future<void> restoreSelectedVault() async {
    final prefs = await SharedPreferences.getInstance();
    final guid = prefs.getString('selectedVaultGuid');
    final name = prefs.getString('selectedVaultName');
    final vaultId = prefs.getString('selectedVaultId');

    print('🔄 Restoring vault from SharedPreferences:');
    print('   guid: $guid');
    print('   name: $name');
    print('   vaultId: $vaultId');

    if (guid != null && guid.isNotEmpty) {
      selectedVault = Vault(
        vaultId: vaultId ?? guid,
        guid: guid,
        name: name ?? 'Vault',
      );
      print('   ✅ Vault restored successfully');
      notifyListeners();
    } else {
      print('   ⚠️ No vault found in SharedPreferences');
    }
  }

  // ==================== ASSIGNMENTS ====================

  Future<bool> approveAssignment({
    required int objectId,
    required int classId,
    required int objectTypeId,
    required int userId,
    required bool approve,
  }) async {
    if (selectedVault == null || accessToken == null || mfilesUserId == null) {
      _setError('Session not ready');
      return false;
    }

    if (userId != mfilesUserId) {
      _setError('You can only approve assignments assigned to you.');
      return false;
    }

    try {
      final url = Uri.parse('$baseUrl/api/objectinstance/ApproveAssignment');

      final body = {
        "vaultGuid": vaultGuidWithBraces,
        "objectId": objectId,
        "objectType": objectTypeId,
        "userID": userId,
        "approve": approve,
      };

      if (kDebugMode) {
        debugPrint('🚀 ApproveAssignment URL: $url');
        debugPrint('📦 Body: ${jsonEncode(body)}');
      }

      final resp = await _authenticatedRequest(
        () => http.post(url, headers: _authHeaders, body: jsonEncode(body)),
      );

      String cleanServerError(int statusCode, String rawBody) {
        final t = rawBody.trimLeft();
        final looksLikeHtml =
            t.startsWith('<!DOCTYPE') ||
            t.startsWith('<html') ||
            t.contains('<title>');
        if (looksLikeHtml) {
          return 'The server rejected this request (HTTP $statusCode). Please try again in a moment.';
        }
        return 'Server returned $statusCode: $rawBody';
      }

      if (resp.statusCode == 200 ||
          resp.statusCode == 201 ||
          resp.statusCode == 204) {
        if (approve) {
          assignedObjects.removeWhere((o) => o.id == objectId);
          notifyListeners();
        }
        return true;
      }

      return false;
    } catch (e) {
      _setError('Error approving assignment: $e');
      return false;
    }
  }

  // ==================== TEMPLATES ====================

  Future<List<Map<String, dynamic>>> fetchClassTemplate({
    required String vaultGuid,
    required int classId,
  }) async {
    if (accessToken == null || mfilesUserId == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/Templates/GetClassTemplate/$vaultGuid/$classId',
    );

    debugPrint('📋 fetchClassTemplate URL: $url');

    final resp = await _authenticatedRequest(
      () => http.get(url, headers: _authHeadersNoJson),
    );

    debugPrint('📋 fetchClassTemplate status: ${resp.statusCode}');
    debugPrint('📋 fetchClassTemplate body: ${resp.body}');

    if (resp.statusCode == 200) {
      final decoded = json.decode(resp.body);
      if (decoded is List) {
        return decoded.cast<Map<String, dynamic>>();
      }
      throw Exception('Unexpected template response shape');
    }

    if (resp.statusCode == 404) {
      return []; // no templates for this class
    }

    throw Exception(
      'fetchClassTemplate failed: ${resp.statusCode} ${resp.body}',
    );
  }

  Future<int?> createObjectFromTemplate(Map<String, dynamic> payload) async {
    if (accessToken == null || mfilesUserId == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse('$baseUrl/api/Templates/ObjectCreation');

    debugPrint('📤 createObjectFromTemplate URL: $url');
    debugPrint('📤 Payload keys: ${payload.keys.toList()}');
    debugPrint('📤 VaultGuid: ${payload['VaultGuid']}');
    debugPrint('📤 ClassID: ${payload['ClassID']}');
    debugPrint('📤 ObjectId (template): ${payload['ObjectId']}');
    debugPrint('📤 UserID: ${payload['UserID']}');
    debugPrint('📤 mfilesCreate: ${payload['mfilesCreate']}');
    final props = payload['Properties'] as List?;
    debugPrint('📤 Properties count: ${props?.length ?? 0}');
    if (props != null) {
      for (final p in props) {
        debugPrint(
          '   prop → id=${p['propId']} '
          'type=${p['propertytype']} '
          'value="${p['value']}" '
          'title="${p['title']}"',
        );
      }
    }
    debugPrint('📤 Full JSON body: ${jsonEncode(payload)}');

    final resp = await _authenticatedRequest(
      () => http.post(url, headers: _authHeaders, body: jsonEncode(payload)),
    );

    debugPrint('📨 createObjectFromTemplate status: ${resp.statusCode}');
    debugPrint('📨 createObjectFromTemplate body: ${resp.body}');

    if (resp.statusCode != 200 && resp.statusCode != 201) {
      throw Exception(
        'createObjectFromTemplate failed: ${resp.statusCode} ${resp.body}',
      );
    }

    // ── Parse the new object's ID from the response and patch properties ──
    // The creation endpoint copies the template file but doesn't apply the
    // submitted Properties array to the new object. We do a follow-up
    // UpdateObjectProps call with the same props to write them properly.

    int? newObjectId;
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map) {
        final raw =
            decoded['objID'] ??
            decoded['objectId'] ??
            decoded['ObjectId'] ??
            decoded['id'] ??
            decoded['Id'];
        if (raw != null) {
          newObjectId = raw is int ? raw : int.tryParse('$raw');
        }
      }
    } catch (_) {}

    if (newObjectId == null || newObjectId <= 0) {
      debugPrint('⚠️ Could not parse new object ID — skipping property patch');
      return null;
    }

    debugPrint('✅ New object ID: $newObjectId');

    // ── Patch the properties onto the new object ──────────────────────────
    if (props == null || props.isEmpty) {
      return newObjectId; // nothing to patch, but we have an ID
    }

    // Convert the template payload props into the format updateObjectProps expects
    final patchProps =
        props
            .map<Map<String, dynamic>>(
              (p) => {
                'id': p['propId'],
                'value': p['value'].toString(),
                'datatype': (p['propertytype'] as String).replaceAll(
                  'MFDataType',
                  'MFDatatype',
                ),
              },
            )
            .toList();

    final classId = payload['ClassID'] as int? ?? 0;

    final ok = await updateObjectProps(
      objectId: newObjectId,
      objectTypeId: 0, // document object type
      classId: classId,
      props: patchProps,
    );

    if (ok) {
      debugPrint('✅ Property patch succeeded for object $newObjectId');
    } else {
      debugPrint('⚠️ Property patch failed: $error');
    }

    return newObjectId;
  }

  /// Creates a new object and links it to [request.oldObjectInternalID] in
  /// one call, via CreateOrAddObject/LinkObject. Mirrors createObject's
  /// response parsing since the backend returns the new object's id the
  /// same way.
  Future<ObjectCreationResult> linkNewObject(LinkObjectRequest request) async {
    _setLoading(true);
    _setError(null);

    try {
      if (selectedVault == null)
        return const ObjectCreationResult(success: false);
      if (accessToken == null)
        return const ObjectCreationResult(success: false);
      if (mfilesUserId == null)
        return const ObjectCreationResult(success: false);

      final url = Uri.parse('$baseUrl/api/CreateOrAddObject/LinkObject');

      final response = await http.post(
        url,
        headers: _authHeaders,
        body: jsonEncode(request.toJson()),
      );

      if (response.statusCode == 200 || response.statusCode == 201) {
        final newId = _extractCreatedObjectId(response.body);
        return ObjectCreationResult(success: true, objectId: newId);
      }

      _setError('Server returned ${response.statusCode}: ${response.body}');
      return const ObjectCreationResult(success: false);
    } catch (e) {
      _setError('Error linking object: $e');
      return const ObjectCreationResult(success: false);
    } finally {
      _setLoading(false);
    }
  }

  Future<List<Map<String, dynamic>>> fetchClassTemplateProps({
    required String vaultGuid,
    required int classId,
    required int objectId,
    required int userId,
  }) async {
    if (accessToken == null) throw Exception('Session not ready');

    final url = Uri.parse(
      '$baseUrl/api/Templates/GetClassTemplateProps/$vaultGuid/$classId/$objectId/$userId',
    );

    final resp = await _authenticatedRequest(
      () => http.get(url, headers: _authHeadersNoJson),
    );

    debugPrint('📋 fetchClassTemplateProps status: ${resp.statusCode}');
    debugPrint('📋 fetchClassTemplateProps body: ${resp.body}');

    if (resp.statusCode == 200) {
      final decoded = json.decode(resp.body);
      if (decoded is List) {
        return decoded.cast<Map<String, dynamic>>();
      }
      throw Exception('Unexpected response shape');
    }

    if (resp.statusCode == 404) return [];

    throw Exception(
      'fetchClassTemplateProps failed: ${resp.statusCode} ${resp.body}',
    );
  }

  Future<List<Map<String, dynamic>>> fetchAllTemplates({
    required String vaultGuid,
  }) async {
    if (accessToken == null || mfilesUserId == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/Templates/GetTemplate/$vaultGuid/$mfilesUserId',
    );

    debugPrint('📋 fetchAllTemplates URL: $url');

    final resp = await _authenticatedRequest(
      () => http.get(url, headers: _authHeadersNoJson),
    );

    debugPrint('📋 fetchAllTemplates status: ${resp.statusCode}');
    debugPrint('📋 fetchAllTemplates body: ${resp.body}');

    if (resp.statusCode == 200) {
      final decoded = json.decode(resp.body);
      if (decoded is List) {
        return decoded.cast<Map<String, dynamic>>();
      }
      throw Exception('Unexpected fetchAllTemplates response shape');
    }

    // Don't silently eat 404s — log them so this class of bug is visible
    if (resp.statusCode == 404) {
      debugPrint(
        '⚠️ GetTemplate 404 — check URL contains vaultGuid AND userId',
      );
      return [];
    }

    throw Exception(
      'fetchAllTemplates failed: ${resp.statusCode} ${resp.body}',
    );
  }

  // ==================== DSS / e-SIGN ====================

  /// Sends a document file to one or more external signees via DSS.
  ///
  ///   POST /api/objectinstance/DSSPostObjectFile
  ///
  /// Call once per email address. The [object_details_screen.dart] loops over
  /// all collected emails and calls this for each one.
  Future<void> dssPostObjectFile({
    required int objectId,
    required int classId,
    required int fileId,
    required int versionId,
    required String vaultGuid,
    required String signerEmail,
  }) async {
    if (accessToken == null) throw Exception('Session not ready');

    final url = Uri.parse('$baseUrl/api/objectinstance/DSSPostObjectFile');

    if (kDebugMode) {
      debugPrint(
        '📤 DSSPostObjectFile → objectId=$objectId '
        'fileId=$fileId signer=$signerEmail',
      );
    }

    final resp = await _authenticatedRequest(
      () => http.post(
        url,
        headers: _dssHeaders, // ← DSS JWT, not EDMS token
        body: jsonEncode({
          'objectid': objectId,
          'classId': classId,
          'fileid': fileId,
          'versionID': versionId,
          'vaultGuid': vaultGuid,
          'signerEmail': signerEmail,
          'userID': mfilesUserId,
        }),
      ),
    );

    if (kDebugMode) {
      debugPrint('📨 DSSPostObjectFile status: ${resp.statusCode}');
      debugPrint('📨 DSSPostObjectFile body: ${resp.body}');
    }

    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception(
        'DSSPostObjectFile failed [${resp.statusCode}]: ${resp.body}',
      );
    }
  }

  /// Self-signs a document using the current user's credentials.
  ///
  ///   POST /api/objectinstance/DSSSelfSignPostObjectFile
  ///
  /// The [signerEmail] should be [userEmail] (stored at login).
  /// The [userId] should be [mfilesUserId].
  Future<String> dssSelfSign({
    required int objectId,
    required int classId,
    required int fileId,
    required int versionId,
    required String vaultGuid,
    required String signerEmail,
    required int userId,
  }) async {
    if (accessToken == null) throw Exception('Session not ready');

    final url = Uri.parse(
      '$baseUrl/api/objectinstance/DSSSelfSignPostObjectFile',
    );

    if (kDebugMode) {
      debugPrint(
        '✍️  DSSSelfSign → objectId=$objectId '
        'fileId=$fileId userId=$userId email=$signerEmail',
      );
    }

    final resp = await _authenticatedRequest(
      () => http.post(
        url,
        headers: _dssHeaders,
        body: jsonEncode({
          'objectid': objectId,
          'classId': classId,
          'fileid': fileId,
          'versionID': versionId,
          'vaultGuid': vaultGuid,
          'signerEmail': signerEmail,
          'userID': userId,
        }),
      ),
    );

    if (kDebugMode) {
      debugPrint('📨 DSSSelfSign status: ${resp.statusCode}');
      debugPrint('📨 DSSSelfSign body: ${resp.body}');
    }

    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('DSSSelfSign failed [${resp.statusCode}]: ${resp.body}');
    }

    final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    final filelink = decoded['filelink'] as String?;
    if (filelink == null || filelink.isEmpty) {
      throw Exception('DSSSelfSign: no filelink in response');
    }
    return filelink;
  }

  // ==================== OBJECT VERSIONS ====================

  Future<List<ObjectVersion>> fetchObjectVersions({
    required int displayObjectId,
    required int classId,
    required int objectTypeId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/ObjectVersions/GetObjectVesions'
      '/$vaultGuidWithBraces/$displayObjectId/$objectTypeId/$mfilesUserId',
    );

    debugPrint('📋 fetchObjectVersions URL: $url');
    debugPrint(
      '📋 fetchObjectVersions params: displayObjectId=$displayObjectId '
      'classId=$classId objectTypeId=$objectTypeId',
    );

    final resp = await _authenticatedRequest(
      () => http.get(url, headers: _authHeadersNoJson),
    );

    debugPrint('📋 GetObjectVersions status: ${resp.statusCode}');
    debugPrint('📋 GetObjectVersions response: ${resp.body}');

    if (resp.statusCode != 200) {
      throw Exception(
        'GetObjectVersions failed: ${resp.statusCode} ${resp.body}',
      );
    }

    final decoded = json.decode(resp.body);
    if (decoded is! List) return <ObjectVersion>[];

    return decoded
        .whereType<Map<String, dynamic>>()
        .map(ObjectVersion.fromJson)
        .toList();
  }

  Future<({List<int> bytes, String? contentType})> fetchObjectFileVersion({
    required int displayObjectId,
    required int versionId,
    required int fileId,
    required int classId,
    required int objectTypeId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      throw Exception('Session not ready');
    }

    final url = Uri.parse(
      '$baseUrl/api/ObjectVersions/GetObjectFileVersion'
      '/$vaultGuidWithBraces/$displayObjectId/$versionId/$fileId/$objectTypeId/$mfilesUserId',
    );

    debugPrint('📥 fetchObjectFileVersion URL: $url');

    final resp = await _authenticatedRequest(
      () => http.get(url, headers: _authHeadersNoJson),
    );

    if (resp.statusCode != 200) {
      throw Exception(
        'GetObjectFileVersion failed: ${resp.statusCode} ${resp.body}',
      );
    }

    // Endpoint wraps the file as JSON: { "base64": "...", "extension": ".pdf" }
    final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    final b64 = decoded['base64'] as String?;
    if (b64 == null || b64.isEmpty) {
      throw Exception('GetObjectFileVersion: response missing base64 payload');
    }

    return (
      bytes: base64Decode(b64),
      contentType: resp.headers['content-type'],
    );
  }

  Future<bool> rollbackToVersion({
    required int objectId,
    required int classId,
    required int versionId,
    required int objectTypeId,
  }) async {
    if (selectedVault == null || mfilesUserId == null || accessToken == null) {
      _setError('Session not ready');
      return false;
    }

    try {
      final url = Uri.parse('$baseUrl/api/ObjectVersions/RollbackToVersion');

      final body = {
        'vaultGuid': vaultGuidWithBraces,
        'objectId': objectId,
        'objectTypeId': objectTypeId,
        'userID': mfilesUserId,
        'versionID': versionId,
        'classId': classId,
      };

      debugPrint('🔄 rollbackToVersion URL: $url');
      debugPrint('📦 Body: ${jsonEncode(body)}');

      final resp = await _authenticatedRequest(
        () => http.post(url, headers: _authHeaders, body: jsonEncode(body)),
      );

      if (resp.statusCode == 200 ||
          resp.statusCode == 201 ||
          resp.statusCode == 204) {
        return true;
      }

      _setError('Rollback failed: ${resp.statusCode} ${resp.body}');
      return false;
    } catch (e) {
      _setError('Error rolling back: $e');
      return false;
    }
  }

  Future<String> downloadAndOpenObjectVersionFile({
    required int displayObjectId,
    required int versionId,
    required int fileId,
    required int classId,
    required int objectTypeId,
    required String fileTitle,
    required String extension,
  }) async {
    final result = await fetchObjectFileVersion(
      displayObjectId: displayObjectId,
      versionId: versionId,
      fileId: fileId,
      classId: classId,
      objectTypeId: objectTypeId,
    );

    final filename = _safeFilename(fileTitle, extension, fileId);
    final dir = await getTemporaryDirectory();
    final filePath = '${dir.path}/$filename';

    final file = File(filePath);
    debugPrint('📝 first bytes: ${result.bytes.take(8).toList()}');
    await file.writeAsBytes(result.bytes, flush: true);

    final opened = await OpenFilex.open(filePath);
    if (opened.type != ResultType.done) {
      throw Exception(opened.message);
    }

    return filePath;
  }
}

// ==================== MODELS (kept outside service) ====================

class WorkflowStateOption {
  final int id;
  final String title;

  WorkflowStateOption({required this.id, required this.title});

  factory WorkflowStateOption.fromJson(Map<String, dynamic> m) {
    return WorkflowStateOption(
      id: (m['id'] as num?)?.toInt() ?? 0,
      title: (m['title'] as String?) ?? '',
    );
  }
}

class WorkflowInfo {
  final String workflowTitle;
  final int workflowId;
  final int currentStateId;
  final String currentStateTitle;
  final String assignmentDesc;
  final List<WorkflowStateOption> nextStates;
  final bool isAssignedToMe;

  WorkflowInfo({
    required this.workflowTitle,
    required this.workflowId,
    required this.currentStateId,
    required this.currentStateTitle,
    required this.assignmentDesc,
    required this.nextStates,
    this.isAssignedToMe = false,
  });

  factory WorkflowInfo.fromJson(Map<String, dynamic> m) {
    final next =
        (m['nextStates'] is List)
            ? (m['nextStates'] as List)
                .whereType<Map<String, dynamic>>()
                .map(WorkflowStateOption.fromJson)
                .toList()
            : <WorkflowStateOption>[];

    return WorkflowInfo(
      workflowTitle: (m['workflowTitle'] as String?) ?? '',
      workflowId: (m['workflowId'] as num?)?.toInt() ?? 0,
      currentStateId:
          (m['currentStateid'] as num?)?.toInt() ??
          (m['currentStateId'] as num?)?.toInt() ??
          0,
      currentStateTitle: (m['currentStateTitle'] as String?) ?? '',
      assignmentDesc: (m['assignmentdesc'] as String?) ?? '',
      nextStates: next,
      isAssignedToMe:
          (m['isAssignedToMe'] as bool?) ??
          (m['assignedToCurrentUser'] as bool?) ??
          (m['isAssignedToCurrentUser'] as bool?) ??
          false,
    );
  }
}

class WorkflowOption {
  final int id;
  final String title;

  WorkflowOption({required this.id, required this.title});

  factory WorkflowOption.fromJson(Map<String, dynamic> m) {
    int toInt(dynamic v) {
      if (v is int) return v;
      if (v is num) return v.toInt();
      return int.tryParse('${v ?? 0}') ?? 0;
    }

    String toStr(dynamic v) => (v ?? '').toString();

    final id = toInt(m['workflowId'] ?? m['id'] ?? m['workflowID']);
    final title = toStr(
      m['workflowTitle'] ?? m['title'] ?? m['name'] ?? m['workflowName'],
    );

    return WorkflowOption(id: id, title: title);
  }
}

class WorkflowDefinition {
  final int workflowId;
  final List<WorkflowStateOption> states;

  WorkflowDefinition({required this.workflowId, required this.states});

  int get initialStateId => states.first.id;

  factory WorkflowDefinition.fromJson(Map<String, dynamic> m) {
    return WorkflowDefinition(
      workflowId: (m['workflowId'] as num).toInt(),
      states:
          (m['states'] as List)
              .map(
                (s) => WorkflowStateOption(
                  id: (s['stateId'] as num).toInt(),
                  title: s['stateName'],
                ),
              )
              .toList(),
    );
  }
}

class VaultWorkflowState {
  final int id;
  final String name;
  final bool isSelectable;

  VaultWorkflowState({
    required this.id,
    required this.name,
    this.isSelectable = true,
  });

  factory VaultWorkflowState.fromJson(Map<String, dynamic> m) {
    return VaultWorkflowState(
      id: (m['stateId'] as num).toInt(),
      name: (m['stateName'] as String?) ?? 'State ${m['stateId']}',
      isSelectable: (m['isSelectable'] as bool?) ?? true,
    );
  }
}

class VaultWorkflowDefinition {
  final int workflowId;
  final String workflowName;
  final int classId;
  final List<VaultWorkflowState> states;

  VaultWorkflowDefinition({
    required this.workflowId,
    required this.workflowName,
    required this.classId,
    required this.states,
  });

  factory VaultWorkflowDefinition.fromJson(Map<String, dynamic> m) {
    final statesRaw = (m['states'] as List?) ?? const [];
    return VaultWorkflowDefinition(
      workflowId: (m['workflowId'] as num).toInt(),
      workflowName:
          (m['workflowName'] as String?) ?? 'Workflow ${m['workflowId']}',
      classId: (m['classId'] as num?)?.toInt() ?? 0,
      states:
          statesRaw
              .map(
                (s) => VaultWorkflowState.fromJson(s as Map<String, dynamic>),
              )
              .toList(),
    );
  }

  /// First state marked selectable, falling back to the first state if none
  /// are flagged. Null only if the workflow has no states at all.
  VaultWorkflowState? get defaultEntryState {
    if (states.isEmpty) return null;
    return states.firstWhere((s) => s.isSelectable, orElse: () => states.first);
  }
}
