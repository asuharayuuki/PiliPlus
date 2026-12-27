import 'dart:async';
import 'dart:io' show Platform;

import 'package:PiliPlus/common/widgets/loading_widget/http_error.dart';
import 'package:PiliPlus/common/widgets/loading_widget/loading_widget.dart';
import 'package:PiliPlus/common/widgets/scaffold/simple_scaffold.dart';
import 'package:PiliPlus/common/widgets/view_sliver_safe_area.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/dlna_last_device.dart';
import 'package:PiliPlus/utils/dlna_utils.dart';
import 'package:PiliPlus/utils/permission_handler.dart';
import 'package:dlna_dart/dlna.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

class DLNAPage extends StatefulWidget {
  const DLNAPage({super.key});

  @override
  State<DLNAPage> createState() => _DLNAPageState();
}

class _DLNAPageState extends State<DLNAPage> {
  final _searcher = DLNAManager();
  final Map<String, DLNADevice> _deviceList = {};
  late final _url = Get.parameters['url']!;
  late final _title = Get.parameters['title'];

  Timer? _timer;
  bool _isSearching = false;
  PermissionStatus? _permissionStatus;
  String? _searchError;
  DLNADevice? _lastDevice;
  String? _lastDeviceKey;

  /// Key of the remembered device shown in the list, if any.
  String? _savedKey;

  /// Keys found by SSDP discovery in the current search.
  final Set<String> _foundKeys = {};

  @override
  void initState() {
    super.initState();
    _addLastDevice();
    _onSearch(isInit: true);
  }

  void _addLastDevice() {
    final device = DlnaLastDevice.load();
    _savedKey = device?.info.URLBase;
    if (device != null) _deviceList[device.info.URLBase] = device;
  }

  /// Removes a device that is no longer remembered from the list, unless the
  /// current search found it or it is the device being cast to.
  void _dropIfNotFound(String key) {
    if (!_foundKeys.contains(key) && key != _lastDeviceKey) {
      _deviceList.remove(key);
    }
  }

  /// Remembers [device], replacing the previously remembered one. Only the
  /// user does this, by long-pressing a device; casting never changes it.
  Future<void> _rememberDevice(String key, DLNADevice device) async {
    normalizeLegacyDlnaControlUrls(device);
    try {
      await DlnaLastDevice.save(device);
    } catch (e) {
      SmartDialog.showToast('记住设备失败: $e');
      return;
    }
    if (_savedKey case final old? when old != key) _dropIfNotFound(old);
    _savedKey = key;
    if (mounted) setState(() {});
    SmartDialog.showToast('已记住此设备');
  }

  /// Deletes the remembered device. Only the user does this, with the
  /// "忘记此设备" button; a failed cast never forgets it.
  void _forgetSavedDevice() {
    final key = _savedKey;
    if (key == null) return;
    DlnaLastDevice.clear();
    _savedKey = null;
    _dropIfNotFound(key);
    if (mounted) setState(() {});
  }

  Future<void> _onSearch({bool isInit = false}) async {
    if (_isSearching) return;
    _isSearching = true;
    _permissionStatus = null;
    _searchError = null;
    if (!isInit && mounted) {
      _lastDevice = null;
      _deviceList.clear();
      _foundKeys.clear();
      _addLastDevice();
      setState(() {});
    }
    try {
      // PiliPlus targets API 37; older systems do not require this permission.
      if (Platform.isAndroid && DeviceUtils.sdkInt >= 37) {
        final status = await Permission.accessLocalNetwork.request();
        if (!mounted) return;
        _permissionStatus = status;
        if (!status.isGranted) return;
      }
      final deviceManager = await _searcher.start();
      if (!mounted) return;
      _timer = Timer(const Duration(seconds: 20), _searcher.stop);
      await for (final deviceList in deviceManager.devices.stream) {
        if (mounted) {
          _deviceList.addAll(deviceList);
          _foundKeys.addAll(deviceList.keys);
          setState(() {});
        }
      }
    } catch (_) {
      _searchError = '搜索设备失败，请检查网络后重试';
    } finally {
      _timer?.cancel();
      _timer = null;
      _searcher.stop();
      if (mounted) {
        setState(() {
          _isSearching = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    _searcher.stop();
    _lastDevice = null;
    _lastDeviceKey = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = ColorScheme.of(context);
    return SimpleScaffold(
      appBar: AppBar(
        title: const Text('投屏'),
        actions: [
          IconButton(
            tooltip: '搜索',
            onPressed: _onSearch,
            icon: const Icon(Icons.refresh),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          if (_isSearching) linearLoading,
          ViewSliverSafeArea.all(sliver: _buildBody(colorScheme)),
        ],
      ),
    );
  }

  Widget _buildBody(ColorScheme colorScheme) {
    if (!_isSearching && _deviceList.isEmpty) {
      if (_permissionStatus case final status? when !status.isGranted) {
        final permanentlyDenied = status.isPermanentlyDenied;
        return HttpError(
          errMsg: permanentlyDenied
              ? '局域网权限未授权，请在系统设置中允许附近的设备，返回后点击搜索'
              : '需要局域网权限才能搜索投屏设备',
          btnText: permanentlyDenied ? '前往设置' : '授予权限',
          onReload: permanentlyDenied ? openAppSettings : _onSearch,
        );
      }
      return HttpError(
        errMsg: _searchError ?? '没有设备',
        onReload: _onSearch,
      );
    }
    if (_deviceList.isNotEmpty) {
      final keys = _deviceList.keys.toList();
      return SliverList.builder(
        itemCount: keys.length,
        itemBuilder: (context, index) {
          final key = keys[index];
          final device = _deviceList[key]!;
          final isCurr = key == _lastDeviceKey;
          final isSaved = key == _savedKey;
          return ListTile(
            title: Text(
              device.info.friendlyName,
              style: isCurr ? TextStyle(color: colorScheme.primary) : null,
            ),
            subtitle: Text(isSaved ? '上次使用 · $key' : key),
            trailing: isSaved
                ? IconButton(
                    tooltip: '忘记此设备',
                    onPressed: _forgetSavedDevice,
                    icon: const Icon(Icons.close),
                  )
                : null,
            onLongPress: () => _rememberDevice(key, device),
            onTap: () async {
              if (isCurr) return;
              normalizeLegacyDlnaControlUrls(device);
              _lastDevice?.pause().ignore();
              _lastDevice = device;
              _lastDeviceKey = key;
              setState(() {});
              try {
                await device.setUrl(_url, title: _title ?? '');
                await device.play();
              } catch (e) {
                // Allow retrying. The remembered device is kept even when
                // casting to it fails: only the user can forget it.
                if (identical(_lastDevice, device)) {
                  _lastDevice = null;
                  _lastDeviceKey = null;
                  if (mounted) setState(() {});
                }
                SmartDialog.showToast('投屏失败: $e');
              }
            },
          );
        },
      );
    }
    return const SliverToBoxAdapter();
  }
}
