import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

void main() {
  FlutterForegroundTask.initCommunicationPort();
  runApp(const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: MapaAlarmaScreen(),
  ));
}

// Callback obligatorio de nivel superior para el Foreground Service
@pragma('vm:entry-point')
void startAlarmTaskCallback() {
  FlutterForegroundTask.setTaskHandler(AlarmaTaskHandler());
}

class AlarmaTaskHandler extends TaskHandler {
  StreamSubscription<Position>? _sub;
  double? _destLat;
  double? _destLng;
  double _radioMetros = 200.0;
  bool _yaDisparada = false;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    _destLat = await FlutterForegroundTask.getData<double>(
      key: 'config_alarma_lat',
    );
    _destLng = await FlutterForegroundTask.getData<double>(
      key: 'config_alarma_lng',
    );
    final radio = await FlutterForegroundTask.getData<double>(
      key: 'config_alarma_radio',
    );

    if (_destLat == null || _destLng == null || radio == null) {
      await FlutterForegroundTask.updateService(
        notificationTitle: 'No se pudo iniciar el seguimiento',
        notificationText: 'Falta la configuración del destino. Reinicia la alarma.',
      );
      return;
    }
    _radioMetros = radio;

    const settings = LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 5,
    );

    _sub = Geolocator.getPositionStream(locationSettings: settings).listen(
      (Position pos) async {
        if (_destLat == null || _destLng == null || _yaDisparada) return;

        final distancia = Geolocator.distanceBetween(
          pos.latitude,
          pos.longitude,
          _destLat!,
          _destLng!,
        );

        // Actualiza la notificación persistente con la distancia actual
        FlutterForegroundTask.updateService(
          notificationTitle: 'Alarma GPS activa',
          notificationText: 'Distancia al destino: ${distancia.toStringAsFixed(0)} m (Radio: ${_radioMetros.toInt()} m)',
        );

        // Envía la distancia a la UI si está abierta
        FlutterForegroundTask.sendDataToMain({
          'lat': pos.latitude,
          'lng': pos.longitude,
          'distancia': distancia,
          'llegada': distancia <= _radioMetros,
        });

        if (distancia <= _radioMetros) {
          _yaDisparada = true;
          FlutterForegroundTask.updateService(
            notificationTitle: '¡Has llegado a tu destino!',
            notificationText: 'Toca para abrir la alarma',
          );
          FlutterForegroundTask.sendDataToMain({'llegada': true});
        }
      },
    );
  }

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    await _sub?.cancel();
  }
}

class MapaAlarmaScreen extends StatefulWidget {
  const MapaAlarmaScreen({super.key});

  @override
  State<MapaAlarmaScreen> createState() => _MapaAlarmaScreenState();
}

class _MapaAlarmaScreenState extends State<MapaAlarmaScreen>
    with WidgetsBindingObserver {
  final MapController _mapController = MapController();
  final AudioPlayer _audioPlayer = AudioPlayer();
  bool _seguirCamara = false;
  bool _moviendoPorCodigo = false;

  StreamSubscription<Position>? _ubicacionSub;
  bool _camaraCentradaInicialmente = false;

  LatLng? _miUbicacion;
  LatLng? _puntoDestino;
  double _radioMetros = 200.0;
  bool _alarmaActiva = false;
  bool _alarmaSonando = false;
  ConfigSonidoAlarma _sonidoSeleccionado = ConfigSonidoAlarma.predeterminado;
  bool _probandoSonido = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inicializarPermisosYServicio();
    FlutterForegroundTask.addTaskDataCallback(_onDatosDesdeServicio);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_alarmaActiva) return; // El ForegroundService maneja el seguimiento activo

    if (state == AppLifecycleState.resumed) {
      _iniciarStreamUbicacionForeground();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _detenerStreamUbicacionForeground();
    }
  }

  Future<void> _inicializarPermisosYServicio() async {
    await FlutterForegroundTask.requestNotificationPermission();

    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) return;

    LocationPermission permiso = await Geolocator.checkPermission();
    if (permiso == LocationPermission.denied) {
      permiso = await Geolocator.requestPermission();
    }
    if (permiso == LocationPermission.denied ||
        permiso == LocationPermission.deniedForever) {
      return;
    }

    // Lectura rápida inicial (fallback a última conocida si tarda)
    Position? pos = await Geolocator.getLastKnownPosition();
    pos ??= await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
    );
    if (!mounted) return;

    _actualizarUbicacionMapa(LatLng(pos.latitude, pos.longitude), centrar: true);

    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'alarma_gps_channel',
        channelName: 'Seguimiento Alarma GPS',
        channelDescription: 'Mantiene activa la vigilancia GPS en segundo plano',
        channelImportance: NotificationChannelImportance.HIGH,
        priority: NotificationPriority.HIGH,
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );

    if (!_alarmaActiva) {
      await _iniciarStreamUbicacionForeground();
    }
  }

  Future<void> _iniciarStreamUbicacionForeground() async {
    if (_ubicacionSub != null || _alarmaActiva) return;

    final permiso = await Geolocator.checkPermission();
    if (permiso == LocationPermission.denied ||
        permiso == LocationPermission.deniedForever) {
      return;
    }

    const settings = LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 5,
    );

    _ubicacionSub = Geolocator.getPositionStream(locationSettings: settings)
        .listen(
      (Position pos) {
        if (!mounted || _alarmaActiva) return;
        _actualizarUbicacionMapa(LatLng(pos.latitude, pos.longitude));
      },
      onError: (_) {
        // Evita caídas no controladas si el usuario apaga el GPS en caliente
      },
    );
  }

  Future<void> _detenerStreamUbicacionForeground() async {
    await _ubicacionSub?.cancel();
    _ubicacionSub = null;
  }

  void _actualizarUbicacionMapa(LatLng nuevaPos, {bool centrar = false}) {
    setState(() {
      _miUbicacion = nuevaPos;
    });

    final debeMover = centrar || !_camaraCentradaInicialmente || _seguirCamara;
    if (!debeMover) return;

    _camaraCentradaInicialmente = true;
    final zoomObjetivo = _camaraCentradaInicialmente ? _mapController.camera.zoom : 15.0;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _miUbicacion == null) return;
      _moviendoPorCodigo = true;
      _mapController.move(_miUbicacion!, zoomObjetivo);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _moviendoPorCodigo = false;
      });
    });
  }

  void _onDatosDesdeServicio(Object data) {
    if (data is! Map) return;

    final lat = data['lat'] as double?;
    final lng = data['lng'] as double?;
    //final dist = data['distancia'] as double?;
    final llegada = data['llegada'] as bool? ?? false;

    if (!mounted) return;

    if (lat != null && lng != null) {
      _actualizarUbicacionMapa(LatLng(lat, lng));
    }

    if (llegada && !_alarmaSonando) {
      _alarmaSonando = true;
      _dispararAlarma();
    }
  }

  Future<void> _alternarAlarma() async {
    if (_puntoDestino == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Toca primero un punto en el mapa')),
      );
      return;
    }

    if (_alarmaActiva) {
      await _detenerSeguimiento();
    } else {
      await _iniciarSeguimiento();
    }
  }

  Future<void> _iniciarSeguimiento() async {
    if (_probandoSonido) {
      await _audioPlayer.stop();
      _probandoSonido = false;
    }

    final tipoAudio = _sonidoSeleccionado.tipo == TipoSonidoAlarma.archivoLocal
        ? 'file'
        : 'asset';

    final datosGuardados = await Future.wait([
      FlutterForegroundTask.saveData(
        key: 'config_alarma_lat',
        value: _puntoDestino!.latitude,
      ),
      FlutterForegroundTask.saveData(
        key: 'config_alarma_lng', 
        value: _puntoDestino!.longitude,
      ),
      FlutterForegroundTask.saveData(
        key: 'config_alarma_radio',
        value: _radioMetros,
      ),
      FlutterForegroundTask.saveData(
        key: 'config_alarma_audio_tipo',
        value: tipoAudio,
      ),
      FlutterForegroundTask.saveData(
        key: 'config_alarma_audio_ruta',
        value: _sonidoSeleccionado.ruta,
      ),
      FlutterForegroundTask.saveData(
        key: 'config_alarma_audio_etiqueta',
        value: _sonidoSeleccionado.etiqueta,
      ),
    ]);

    if (datosGuardados.contains(false)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No se pudo guardar la configuración de la alarma')),
        );
      }
      return;
    }

    await _detenerStreamUbicacionForeground();

    final resultado = await FlutterForegroundTask.startService(
      serviceId: 1001,
      notificationTitle: 'Alarma GPS activa',
      notificationText: 'Preparando seguimiento de ubicación...',
      callback: startAlarmTaskCallback,
    );

    if (resultado case ServiceRequestFailure(:final error)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo iniciar el seguimiento: $error')),
        );
      }
      return;
    }

    if (!mounted) return;
    setState(() {
      _alarmaActiva = true;
      _alarmaSonando = false;
    });
  }

  Future<void> _detenerSeguimiento() async {
    await FlutterForegroundTask.stopService();
    await _iniciarStreamUbicacionForeground();
    await _audioPlayer.stop();
    _probandoSonido = false;
    if (!mounted) return;

    setState(() {
      _alarmaActiva = false;
      _alarmaSonando = false;
    });
  }

  Future<void> _dispararAlarma() async {
    await _audioPlayer.setReleaseMode(ReleaseMode.loop);
    //await _audioPlayer.play(AssetSource('alarma.mp3'));
    await _reproducirConfigSonido(_sonidoSeleccionado);

    if (!mounted) return;

    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => PantallaAlarma(
          onDetener: () async {
            await _detenerSeguimiento();
            if (context.mounted) Navigator.pop(context);
          },
        ),
      ),
    );
  }

  void _centrarEnMiUbicacion({bool activarSeguimiento = false}) {
    final destino = _miUbicacion;
    if (destino == null) return;

    final zoomActual = _mapController.camera.zoom;
    _moviendoPorCodigo = true;
    _mapController.move(destino, zoomActual);

    if (activarSeguimiento && !_seguirCamara) {
      setState(() => _seguirCamara = true);
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _moviendoPorCodigo = false;
    });
  }

  void _alternarSeguimientoCamara() {
    if (_miUbicacion == null) return;

    final nuevoEstado = !_seguirCamara;
    setState(() => _seguirCamara = nuevoEstado);

    if (nuevoEstado) {
      _centrarEnMiUbicacion(activarSeguimiento: true);
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 1),
        content: Text(
          nuevoEstado
              ? 'Seguimiento automático de cámara activado'
              : 'Seguimiento automático desactivado',
        ),
      ),
    );
  }

  void _mostrarAyudaCamara() {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Controles del mapa'),
        content: const Text(
          '• 1 toque en centrar: mueve el mapa a tu ubicación actual.\n'
          '• Mantener pulsado centrar: activa o desactiva el seguimiento automático de cámara.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Entendido'),
          ),
        ],
      ),
    );
  }

  Future<void> _seleccionarArchivoAudio() async {
    final resultado = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['mp3', 'wav', 'ogg', 'm4a', 'aac'],
    );
    if (resultado.isEmpty) return;

    final picked = resultado.first;
    if (picked.path == null) return;

    final dir = await getApplicationDocumentsDirectory();
    final carpeta = Directory('${dir.path}/sonidos');
    if (!await carpeta.exists()) {
      await carpeta.create(recursive: true);
    }

    final ext = picked.extension?.toLowerCase() ?? 'mp3';
    final destino = File('${carpeta.path}/alarma_custom.$ext');
    await File(picked.path!).copy(destino.path);

    if (!mounted) return;
    setState(() {
      _sonidoSeleccionado = ConfigSonidoAlarma(
        tipo: TipoSonidoAlarma.archivoLocal,
        ruta: destino.path,
        etiqueta: picked.name,
      );
    });
  }

  Future<void> _alternarVistaPrevia() async {
    if (_probandoSonido) {
      await _audioPlayer.stop();
      if (mounted) setState(() => _probandoSonido = false);
      return;
    }
    await _audioPlayer.setReleaseMode(ReleaseMode.loop);
    await _reproducirConfigSonido(_sonidoSeleccionado);
    if (mounted) setState(() => _probandoSonido = true);
  }

  Future<void> _reproducirConfigSonido(ConfigSonidoAlarma config) async {
    try {
      if (config.tipo == TipoSonidoAlarma.archivoLocal) {
        final archivo = File(config.ruta);
        if (await archivo.exists()) {
          await _audioPlayer.play(DeviceFileSource(archivo.path));
          return;
        }
      }
      await _audioPlayer.play(AssetSource('alarma.mp3'));
    } catch (_) {
      await _audioPlayer.play(AssetSource('alarma.mp3'));
    }
  }

  void _mostrarOpcionesSonido() {
    showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.graphic_eq),
              title: const Text('Predeterminada (assets/alarma.mp3)'),
              onTap: () {
                Navigator.pop(context);
                setState(() => _sonidoSeleccionado = ConfigSonidoAlarma.predeterminado);
              },
            ),
            ListTile(
              leading: const Icon(Icons.folder_open),
              title: const Text('Elegir archivo de audio'),
              onTap: () async {
                Navigator.pop(context);
                await _seleccionarArchivoAudio();
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    FlutterForegroundTask.removeTaskDataCallback(_onDatosDesdeServicio);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_detenerStreamUbicacionForeground());
    _audioPlayer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return WithForegroundTask(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Algeofen - Alarma GPS'),
          backgroundColor: _alarmaActiva ? Colors.green[700] : Colors.blue[800],
          foregroundColor: Colors.white,
        ),
        body: Stack(
          children: [
            Positioned.fill(
              child: FlutterMap(
                mapController: _mapController,
                options: MapOptions(
                  initialCenter: _miUbicacion ?? const LatLng(21.0953, -89.2833),
                  initialZoom: 14.0,
                  onPositionChanged: (camera, hasGesture) {
                    if (hasGesture && !_moviendoPorCodigo && _seguirCamara) {
                      setState(() {
                        _seguirCamara = false;
                      });
                    }
                  },
                  onTap: (tapPosition, point) {
                    if (!_alarmaActiva) {
                      setState(() {
                        _puntoDestino = point;
                      });
                    }
                  },
                ),
                children: [
                  TileLayer(
                    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                    userAgentPackageName: 'com.ejemplo.alarma_gps',
                  ),
                  if (_puntoDestino != null)
                    CircleLayer(
                      circles: [
                        CircleMarker(
                          point: _puntoDestino!,
                          radius: _radioMetros,
                          useRadiusInMeter: true,
                          color: Colors.red.withValues(alpha: 0.25),
                          borderColor: Colors.red,
                          borderStrokeWidth: 2,
                        ),
                      ],
                    ),
                  MarkerLayer(
                    markers: [
                      if (_miUbicacion != null)
                        Marker(
                          point: _miUbicacion!,
                          width: 40,
                          height: 40,
                          child: const Icon(Icons.my_location, color: Colors.blue, size: 32),
                        ),
                      if (_puntoDestino != null)
                        Marker(
                          point: _puntoDestino!,
                          width: 40,
                          height: 40,
                          child: const Icon(Icons.location_pin, color: Colors.red, size: 40),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_miUbicacion != null)
                      Align(
                        alignment: Alignment.centerRight,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _BotonFlotanteMapa(
                              size: 40,
                              backgroundColor: Colors.white,
                              iconColor: Colors.blue[800]!,
                              icon: Icons.help_outline,
                              onTap: _mostrarAyudaCamara,
                            ),
                            const SizedBox(height: 10),
                            _BotonFlotanteMapa(
                              size: 44,
                              backgroundColor: _seguirCamara ? Colors.blue[800]! : Colors.white,
                              iconColor: _seguirCamara ? Colors.white : Colors.blue[800]!,
                              icon: _seguirCamara ? Icons.gps_fixed : Icons.my_location,
                              onTap: () => _centrarEnMiUbicacion(activarSeguimiento: false),
                              onLongPress: _alternarSeguimientoCamara,
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 12),
                    Card(
                      elevation: 6,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                      child: Padding(
                        padding: const EdgeInsets.all(16.0),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Text('Radio de alarma:'),
                                Text(
                                  '${_radioMetros.toInt()} m',
                                  style: const TextStyle(fontWeight: FontWeight.bold),
                                ),
                              ],
                            ),
                            Slider(
                              value: _radioMetros,
                              min: 50,
                              max: 1000,
                              divisions: 19,
                              onChanged: _alarmaActiva
                                  ? null
                                  : (valor) => setState(() => _radioMetros = valor),
                            ),
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              enabled: !_alarmaActiva,
                              leading: const Icon(Icons.music_note),
                              title: const Text('Sonido de alarma'),
                              subtitle: Text(_sonidoSeleccionado.etiqueta, maxLines: 1, overflow: TextOverflow.ellipsis),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    icon: Icon(_probandoSonido ? Icons.stop_circle : Icons.play_circle),
                                    onPressed: _alternarVistaPrevia,
                                  ),
                                  TextButton(
                                    onPressed: _alarmaActiva ? null : _mostrarOpcionesSonido,
                                    child: const Text('Cambiar'),
                                  ),
                                ],
                              ),
                              onTap: _alarmaActiva ? null : _mostrarOpcionesSonido,
                            ),
                            SizedBox(
                              width: double.infinity,
                              child: ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: _alarmaActiva ? Colors.red : Colors.blue[800],
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(vertical: 14),
                                ),
                                onPressed: _alternarAlarma,
                                icon: Icon(_alarmaActiva ? Icons.stop : Icons.alarm_add),
                                label: Text(_alarmaActiva ? 'Desactivar Alarma' : 'Activar Alarma'),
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
          ],
        ),
      ),
    );
  }
}

class PantallaAlarma extends StatelessWidget {
  final VoidCallback onDetener;

  const PantallaAlarma({super.key, required this.onDetener});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.red[800],
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.alarm_on, size: 120, color: Colors.white),
                const SizedBox(height: 24),
                const Text(
                  '¡HAS LLEGADO!',
                  style: TextStyle(
                    fontSize: 34,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Estás dentro del punto GPS seleccionado.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 18, color: Colors.white70),
                ),
                const SizedBox(height: 48),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.red[800],
                    padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 18),
                    textStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                  onPressed: onDetener,
                  child: const Text('DETENER ALARMA'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// Al final de main.dart (después de PantallaAlarma) o arriba de MapaAlarmaScreen
class _BotonFlotanteMapa extends StatelessWidget {
  final double size;
  final Color backgroundColor;
  final Color iconColor;
  final IconData icon;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const _BotonFlotanteMapa({
    required this.size,
    required this.backgroundColor,
    required this.iconColor,
    required this.icon,
    required this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: backgroundColor,
      elevation: 6,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(icon, size: 20, color: iconColor),
        ),
      ),
    );
  }
}

enum TipoSonidoAlarma { asset, archivoLocal }

class ConfigSonidoAlarma {
  final TipoSonidoAlarma tipo;
  final String ruta;
  final String etiqueta;

  const ConfigSonidoAlarma({
    required this.tipo,
    required this.ruta,
    required this.etiqueta,
  });

  static const predeterminado = ConfigSonidoAlarma(
    tipo: TipoSonidoAlarma.asset,
    ruta: 'alarma.mp3',
    etiqueta: 'Predeterminada (alarma.mp3)',
  );
}