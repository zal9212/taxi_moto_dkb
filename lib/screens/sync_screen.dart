import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../services/sync_service.dart';

class SyncScreen extends StatefulWidget {
  const SyncScreen({
    super.key,
    this.requireServerLogin = false,
    this.onConnected,
  });

  final bool requireServerLogin;
  final VoidCallback? onConnected;

  @override
  State<SyncScreen> createState() => _SyncScreenState();
}

class _SyncScreenState extends State<SyncScreen> {
  final _server = TextEditingController();
  final _phoneNumber = TextEditingController();
  final _phoneDuCompte = TextEditingController();
  final _pin = TextEditingController();
  final _deviceName = TextEditingController(text: 'Mon telephone');
  bool _connexion = false;
  bool _charge = true;
  bool _connecte = false;
  List<Map<String, dynamic>> _appareils = [];
  String? _erreurChargement;

  @override
  void initState() {
    super.initState();
    _charger();
  }

  @override
  void dispose() {
    _server.dispose();
    _phoneNumber.dispose();
    _phoneDuCompte.dispose();
    _pin.dispose();
    _deviceName.dispose();
    super.dispose();
  }

  Future<void> _charger() async {
    _server.text = await SyncService.obtenirServeur() ?? '';
    _connecte = await SyncService.estConnecte();
    if (_connecte) {
      try {
        _phoneDuCompte.text = await SyncService.numeroTelephoneCompte();
        _appareils = await SyncService.appareilsConnectes();
      } catch (e) {
        _erreurChargement = '$e';
      }
    }
    if (mounted) setState(() => _charge = false);
  }

  Future<void> _executer(Future<void> Function() action) async {
    setState(() => _connexion = true);
    try {
      await action();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _connexion = false);
    }
  }

  Future<void> _authentifier() async {
    await _executer(() async {
      await SyncService.enregistrerServeur(_server.text);
      await SyncService.login(_phoneNumber.text, _pin.text, _deviceName.text);
      _phoneDuCompte.text = _phoneNumber.text.trim();
      _connecte = true;
      _erreurChargement = null;
      String? erreurSynchronisation;
      try {
        final restored = await SyncService.telechargerSnapshotSiDisponible();
        if (!restored) await SyncService.envoyerSnapshot(force: true);
      } catch (error) {
        erreurSynchronisation = '$error';
      }
      try {
        _appareils = await SyncService.appareilsConnectes();
      } catch (error) {
        _erreurChargement = '$error';
      }
      if (erreurSynchronisation != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Connexion au compte reussie, synchronisation en attente : $erreurSynchronisation'),
          ),
        );
      }
      if (widget.requireServerLogin) {
        widget.onConnected?.call();
        return;
      }
      if (mounted) setState(() {});
    });
  }

  Future<void> _modifierNumeroTelephone() async {
    final numeroController = TextEditingController(text: _phoneDuCompte.text);
    final pinController = TextEditingController();
    final confirmer = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Modifier le numéro de téléphone'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: numeroController,
              keyboardType: TextInputType.phone,
              maxLength: 16,
              decoration: const InputDecoration(
                labelText: 'Nouveau numéro international',
                hintText: '+224600000000',
              ),
            ),
            TextField(
              controller: pinController,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 4,
              decoration: const InputDecoration(labelText: 'PIN actuel'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Annuler'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Modifier'),
          ),
        ],
      ),
    );

    if (confirmer == true && mounted) {
      await _executer(() async {
        _phoneDuCompte.text = await SyncService.changerNumeroTelephone(
          numeroController.text,
          pinController.text,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Numéro de téléphone mis à jour')),
          );
        }
      });
    }
    numeroController.dispose();
    pinController.dispose();
  }

  Future<void> _desactiverAppareil(Map<String, dynamic> appareil) async {
    final confirmer = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Desactiver cet appareil ?'),
        content: Text(
          '${appareil['device_name']} ne pourra plus synchroniser ses donnees. '
          'Ses donnees locales ne seront pas effacees.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Annuler')),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Desactiver')),
        ],
      ),
    );
    if (confirmer != true) return;

    await _executer(() async {
      await SyncService.desactiverAppareil(appareil['session_id'] as String);
      if (appareil['is_current'] == true) {
        await SyncService.supprimerConnexion();
        _appareils = [];
        _connecte = false;
      } else {
        _appareils = await SyncService.appareilsConnectes();
      }
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_charge) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    return PopScope(
      canPop: !widget.requireServerLogin || _connecte,
      child: Scaffold(
        appBar: AppBar(title: const Text('Compte et synchronisation')),
        body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Icon(Icons.cloud_sync_outlined,
              size: 48, color: AppColors.accentLime),
          const SizedBox(height: 12),
          Text(
            _connecte ? 'Compte synchronise' : 'Connectez ce telephone',
            textAlign: TextAlign.center,
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
          ),
          const SizedBox(height: 24),
          TextField(
            controller: _server,
            enabled: !_connecte,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Adresse du serveur',
              hintText: 'https://douka.example.com',
            ),
          ),
          const SizedBox(height: 12),
          if (!_connecte) ...[
            TextField(
              controller: _phoneNumber,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                labelText: 'Numero de telephone',
                hintText: '+224600000000',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _pin,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 4,
              decoration: const InputDecoration(
                labelText: 'Code PIN',
                hintText: 'Les 4 chiffres du verrouillage',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _deviceName,
              maxLength: 100,
              decoration:
                  const InputDecoration(labelText: 'Nom de cet appareil'),
            ),
            const SizedBox(height: 12),
            ElevatedButton(
              onPressed: _connexion ? null : _authentifier,
              child: const Text('Se connecter'),
            ),
          ] else ...[
            Card(
              child: ListTile(
                leading: const Icon(Icons.phone_android),
                title: const Text('Numéro de connexion'),
                subtitle: Text(_phoneDuCompte.text),
                trailing: IconButton(
                  tooltip: 'Modifier le numéro',
                  onPressed: _connexion ? null : _modifierNumeroTelephone,
                  icon: const Icon(Icons.edit_outlined),
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text('Appareils autorises',
                style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            if (_erreurChargement != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(_erreurChargement!,
                    style: const TextStyle(color: Colors.red)),
              ),
            for (final appareil in _appareils)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.phone_android),
                  title: Text(
                    '${appareil['device_name']}${appareil['is_current'] == true ? ' (cet appareil)' : ''}',
                  ),
                  subtitle: Text(
                    'Derniere activite : ${DateTime.parse(appareil['last_seen_at'] as String).toLocal()}',
                  ),
                  trailing: IconButton(
                    tooltip: 'Desactiver',
                    onPressed:
                        _connexion ? null : () => _desactiverAppareil(appareil),
                    icon: const Icon(Icons.block_outlined, color: Colors.red),
                  ),
                ),
              ),
            OutlinedButton(
              onPressed: _connexion
                  ? null
                  : () async {
                      await _executer(() async {
                        await SyncService.supprimerConnexion();
                        _connecte = false;
                        _appareils = [];
                      });
                      if (mounted) setState(() {});
                    },
              child: const Text('Se deconnecter'),
            ),
          ],
        ],
        ),
      ),
    );
  }
}
