import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'backup_service.dart';
import 'database_service.dart';

class SyncService {
  SyncService._();

  static const _storage = FlutterSecureStorage();
  static const _tokenKey = 'sync_access_token';
  static const _urlKey = 'sync_server_url';
  static const _lastSnapshotKey = 'sync_last_snapshot';
  static const _deviceKeyStorage = 'sync_device_key';
  static const _pendingPinKey = 'sync_pending_pin';
  static Future<void>? _synchronisationEnCours;

  static Future<void> enregistrerServeur(String url) async {
    var clean = url.trim();
    if (clean.isEmpty) throw ArgumentError('URL du serveur obligatoire');
    if (!clean.contains('://')) clean = 'https://$clean';
    final uri = Uri.tryParse(clean);
    final localhost = uri?.host == 'localhost' || uri?.host == '127.0.0.1';
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.scheme != 'https' && !(uri.scheme == 'http' && localhost))) {
      throw ArgumentError(
          'Saisissez un domaine valide, par exemple https://taxi.doukatech.com');
    }
    final baseUrl =
        clean.endsWith('/') ? clean.substring(0, clean.length - 1) : clean;
    late final http.Response response;
    try {
      response = await http
          .get(Uri.parse('$baseUrl/health'))
          .timeout(const Duration(seconds: 8));
    } on SocketException {
      throw Exception('Serveur inaccessible. Verifiez le domaine et Internet.');
    } on TimeoutException {
      throw Exception('Le serveur ne repond pas (delai depasse).');
    } on http.ClientException {
      throw Exception('Impossible de joindre le serveur configure.');
    }
    if (response.statusCode != 200) {
      throw Exception(
          'Le serveur a repondu avec le code ${response.statusCode}.');
    }
    dynamic health;
    try {
      health = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw Exception('La reponse /health du serveur est invalide.');
    }
    if (health is! Map<String, dynamic> || health['status'] != 'ok') {
      throw Exception(
          'Cette adresse ne correspond pas a l’API de synchronisation.');
    }
    await _storage.write(key: _urlKey, value: baseUrl);
  }

  static Future<String?> obtenirServeur() => _storage.read(key: _urlKey);

  static Future<bool> estConnecte() async {
    final token = await _storage.read(key: _tokenKey);
    return token != null && token.isNotEmpty;
  }

  static Future<String> obtenirJeton() async {
    final token = await _storage.read(key: _tokenKey);
    if (token == null || token.isEmpty) {
      throw Exception('Connectez-vous avant de synchroniser');
    }
    return token;
  }

  static Future<void> supprimerConnexion() async {
    await _storage.delete(key: _tokenKey);
    await _storage.delete(key: _lastSnapshotKey);
  }

  static Future<void> changerPinBackend(String pin) async {
    if (!await estConnecte()) return;
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) return;
    await _storage.write(key: _pendingPinKey, value: pin);
    final response = await http.post(
      Uri.parse('$baseUrl/auth/pin'),
      headers: await _headers(),
      body: jsonEncode({'pin': pin}),
    );
    final body = _decode(response);
    if (response.statusCode >= 400) {
      throw Exception(
          body['detail']?.toString() ?? 'Echec de la mise a jour du PIN');
    }
    await _storage.delete(key: _pendingPinKey);
  }

  static Future<void> login(
      String phoneNumber, String pin, String deviceName) async {
    await _auth('/auth/login', phoneNumber, pin, deviceName);
  }

  static Future<void> _auth(
    String path,
    String phoneNumber,
    String pin,
    String deviceName,
  ) async {
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) throw Exception('Configurez l\'adresse du serveur');
    var deviceKey = await _storage.read(key: _deviceKeyStorage);
    if (deviceKey == null) {
      deviceKey = const Uuid().v4();
      await _storage.write(key: _deviceKeyStorage, value: deviceKey);
    }

    final response = await http.post(
      Uri.parse('$baseUrl$path'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'phone_number': phoneNumber.trim(),
        'pin': pin,
        'device_key': deviceKey,
        'device_name': deviceName.trim(),
      }),
    );
    final body = _decode(response);
    if (response.statusCode >= 400) {
      throw Exception(
          body['detail']?.toString() ?? 'Erreur d\'authentification');
    }
    await _storage.write(key: _tokenKey, value: body['access_token'] as String);
  }

  static Future<List<Map<String, dynamic>>> appareilsConnectes() async {
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) throw Exception('Configurez l\'adresse du serveur');
    final response = await http.get(Uri.parse('$baseUrl/devices'),
        headers: await _headers());
    final body = _decode(response);
    if (response.statusCode >= 400) {
      throw Exception(
          body['detail']?.toString() ?? 'Impossible de charger les appareils');
    }
    return (body['devices'] as List<dynamic>? ?? const [])
        .map((item) => Map<String, dynamic>.from(item as Map))
        .toList();
  }

  static Future<String> numeroTelephoneCompte() async {
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) throw Exception('Configurez l\'adresse du serveur');
    final response = await http.get(Uri.parse('$baseUrl/account'),
        headers: await _headers());
    final body = _decode(response);
    if (response.statusCode >= 400) {
      throw Exception(
          body['detail']?.toString() ?? 'Impossible de charger le compte');
    }
    return body['phone_number'] as String;
  }

  static Future<String> changerNumeroTelephone(
      String phoneNumber, String pin) async {
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) throw Exception('Configurez l\'adresse du serveur');
    final response = await http.post(
      Uri.parse('$baseUrl/auth/phone'),
      headers: await _headers(),
      body: jsonEncode({'phone_number': phoneNumber.trim(), 'pin': pin}),
    );
    final body = _decode(response);
    if (response.statusCode >= 400) {
      throw Exception(
          body['detail']?.toString() ?? 'Echec de la mise a jour du numero');
    }
    return body['phone_number'] as String;
  }

  static Future<void> desactiverAppareil(String sessionId) async {
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) throw Exception('Configurez l\'adresse du serveur');
    final response = await http.post(
      Uri.parse('$baseUrl/devices/$sessionId/revoke'),
      headers: await _headers(),
    );
    if (response.statusCode >= 400) {
      final body = _decode(response);
      throw Exception(body['detail']?.toString() ??
          'Impossible de desactiver cet appareil');
    }
  }

  /// Envoie une copie coherente de SQLite, sans fermer la base des ecrans.
  /// Aucun transfert n'a lieu si les donnees n'ont pas change.
  static Future<void> envoyerSnapshot({bool force = false}) async {
    if (!await estConnecte()) return;
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) return;

    final etat = await DatabaseService.instance.etatSynchronisation();
    if (!force && !etat.dirty) return;
    final directory = await getTemporaryDirectory();
    final localPath = p.join(directory.path, 'douka_sync_snapshot.db');
    final localFile = File(localPath);
    if (await localFile.exists()) await localFile.delete();
    await DatabaseService.instance.creerCopieSynchronisation(localPath);

    try {
      final request =
          http.MultipartRequest('POST', Uri.parse('$baseUrl/sync/snapshot'));
      request.headers['Authorization'] = 'Bearer ${await obtenirJeton()}';
      request.fields['last_changed_at'] =
          etat.lastChangedAt?.toUtc().toIso8601String() ??
              DateTime.now().toUtc().toIso8601String();
      request.files.add(await http.MultipartFile.fromPath('file', localPath,
          filename: 'douka.db'));
      final streamed =
          await request.send().timeout(const Duration(seconds: 12));
      final response = await http.Response.fromStream(streamed);
      if (response.statusCode == 401) {
        await _effacerSessionLocale();
        throw Exception('Cet appareil n’est plus autorise a synchroniser');
      }
      if (response.statusCode == 409) {
        await telechargerSnapshotSiDisponible(force: true);
        return;
      }
      if (response.statusCode >= 400) {
        throw Exception(
            'Echec de l\'envoi du snapshot (${response.statusCode})');
      }
      final body = _decode(response);
      final modifiedAt = body['modified_at'] as String?;
      if (modifiedAt != null) {
        await _storage.write(key: _lastSnapshotKey, value: modifiedAt);
      }
      await DatabaseService.instance
          .marquerSynchronisationTerminee(etat.revision);
    } finally {
      if (await localFile.exists()) await localFile.delete();
    }
  }

  /// Telecharge le snapshot serveur uniquement s'il est plus recent que le
  /// dernier snapshot traite localement.
  static Future<bool> telechargerSnapshotSiDisponible(
      {bool force = false}) async {
    if (!await estConnecte()) return false;
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) return false;

    final metadata = await http.head(
      Uri.parse('$baseUrl/sync/snapshot'),
      headers: await _headers(),
    );
    if (metadata.statusCode == 401) {
      await _effacerSessionLocale();
      return false;
    }
    if (metadata.statusCode == 404) return false;
    if (metadata.statusCode >= 400) {
      throw Exception(
          'Echec de verification du snapshot (${metadata.statusCode})');
    }
    final remoteTimestamp = metadata.headers['x-snapshot-modified-at'];
    if (remoteTimestamp == null) {
      throw Exception('Le serveur n\'a pas retourne la date du snapshot');
    }
    final previousTimestamp = await _storage.read(key: _lastSnapshotKey);
    if (!force && previousTimestamp != null) {
      final previous = DateTime.parse(previousTimestamp);
      if (!DateTime.parse(remoteTimestamp).isAfter(previous)) return false;
    }

    final response = await http.get(
      Uri.parse('$baseUrl/sync/snapshot'),
      headers: await _headers(),
    );
    if (response.statusCode == 401) {
      await _effacerSessionLocale();
      return false;
    }
    if (response.statusCode == 404) return false;
    if (response.statusCode >= 400) {
      throw Exception(
          'Echec du chargement du snapshot (${response.statusCode})');
    }

    final temp = await getTemporaryDirectory();
    final file = File('${temp.path}/douka_server_snapshot.db');
    await file.writeAsBytes(response.bodyBytes, flush: true);
    await BackupService.restaurer(file.path);
    final etat = await DatabaseService.instance.etatSynchronisation();
    await DatabaseService.instance
        .marquerSynchronisationTerminee(etat.revision);
    await _storage.write(key: _lastSnapshotKey, value: remoteTimestamp);
    return true;
  }

  static Future<void> _effacerSessionLocale() async {
    await _storage.delete(key: _tokenKey);
    await _storage.delete(key: _lastSnapshotKey);
  }

  /// Envoie les donnees locales modifiees; sinon ne telecharge qu'un snapshot
  /// serveur plus recent. L'authentification n'est pas refaite ici.
  static Future<void> synchroniserMaintenant() async {
    if (_synchronisationEnCours != null) return _synchronisationEnCours!;
    final operation = _synchroniser();
    _synchronisationEnCours = operation;
    try {
      await operation;
    } finally {
      _synchronisationEnCours = null;
    }
  }

  static Future<void> _synchroniser() async {
    if (!await estConnecte()) return;
    final pendingPin = await _storage.read(key: _pendingPinKey);
    if (pendingPin != null) {
      await changerPinBackend(pendingPin);
    }
    final etat = await DatabaseService.instance.etatSynchronisation();
    final baseUrl = await obtenirServeur();
    if (baseUrl == null) return;
    final metadata = await http.head(
      Uri.parse('$baseUrl/sync/snapshot'),
      headers: await _headers(),
    );
    if (metadata.statusCode != 404 && metadata.statusCode >= 400) {
      throw Exception(
          'Echec de verification du snapshot (${metadata.statusCode})');
    }

    if (metadata.statusCode == 404) {
      await envoyerSnapshot(force: true);
      return;
    }

    if (etat.dirty) {
      final remoteTimestamp = metadata.headers['x-snapshot-modified-at'];
      if (remoteTimestamp == null) {
        throw Exception('Le serveur n\'a pas retourne la date du snapshot');
      }
      final localChangedAt = etat.lastChangedAt;
      if (localChangedAt != null &&
          DateTime.parse(remoteTimestamp).isAfter(localChangedAt.toUtc())) {
        await telechargerSnapshotSiDisponible(force: true);
        return;
      }
      await envoyerSnapshot();
      return;
    }
    await telechargerSnapshotSiDisponible();
  }

  static Future<Map<String, String>> _headers() async => {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer ${await obtenirJeton()}',
      };

  static Map<String, dynamic> _decode(http.Response response) {
    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }
}
