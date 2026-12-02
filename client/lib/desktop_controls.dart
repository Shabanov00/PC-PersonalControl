import 'dart:io';

import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';

class DesktopControlSnapshot {
  const DesktopControlSnapshot({
    this.volumePercent,
    this.volumeMuted,
    this.brightnessPercent,
    this.volumeError,
    this.brightnessError,
  });

  final int? volumePercent;
  final bool? volumeMuted;
  final int? brightnessPercent;
  final String? volumeError;
  final String? brightnessError;

  int? get volumeSegment =>
      volumePercent == null ? null : (volumePercent! * 17 / 100).round();

  int? get brightnessSegment => brightnessPercent == null
      ? null
      : (brightnessPercent! * 16 / 100).round();
}

abstract interface class DesktopControls {
  Future<DesktopControlSnapshot> readSnapshot();

  Future<void> adjustVolume(int segments);

  Future<void> adjustVolumePercent(int percent);

  Future<void> setVolumePercent(int percent);

  Future<void> toggleMute();

  Future<void> adjustBrightness(int segments);
}

class SystemDesktopControls implements DesktopControls {
  static const _volumeSegments = 17;
  static const _brightnessSegments = 16;
  static const _volumeStep = 1 / _volumeSegments;
  static const _brightnessStep = 1 / _brightnessSegments;

  @override
  Future<DesktopControlSnapshot> readSnapshot() async {
    int? volumePercent;
    bool? volumeMuted;
    int? brightnessPercent;
    String? volumeError;
    String? brightnessError;

    try {
      volumePercent =
          (await VolumeController.instance.getVolume() * 100).round();
      volumeMuted = await VolumeController.instance.isMuted();
    } on Object catch (error) {
      volumeError = _describe(error);
    }

    try {
      if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) {
        throw UnsupportedError('Платформа не поддерживает яркость экрана.');
      }
      brightnessPercent =
          (await ScreenBrightness.instance.system * 100).round();
    } on Object catch (error) {
      brightnessError = _describe(error);
    }

    return DesktopControlSnapshot(
      volumePercent: volumePercent,
      volumeMuted: volumeMuted,
      brightnessPercent: brightnessPercent,
      volumeError: volumeError,
      brightnessError: brightnessError,
    );
  }

  @override
  Future<void> adjustVolume(int segments) async {
    final current = await VolumeController.instance.getVolume();
    final next =
        ((current / _volumeStep).round() + segments).clamp(0, _volumeSegments);
    await VolumeController.instance.setVolume((next * _volumeStep).toDouble());
  }

  @override
  Future<void> adjustVolumePercent(int percent) async {
    final current = await VolumeController.instance.getVolume();
    final next = ((current * 100).round() + percent).clamp(0, 100);
    await VolumeController.instance.setVolume(next / 100);
  }

  @override
  Future<void> setVolumePercent(int percent) async {
    await VolumeController.instance.setVolume(percent.clamp(0, 100) / 100);
  }

  @override
  Future<void> toggleMute() async {
    final muted = await VolumeController.instance.isMuted();
    await VolumeController.instance.setMute(!muted);
  }

  @override
  Future<void> adjustBrightness(int segments) async {
    final current = await ScreenBrightness.instance.system;
    final next = ((current / _brightnessStep).round() + segments)
        .clamp(0, _brightnessSegments);
    await ScreenBrightness.instance.setSystemScreenBrightness(
      (next * _brightnessStep).toDouble(),
    );
  }

  String _describe(Object error) {
    final text = error.toString();
    return text.startsWith('Exception: ')
        ? text.substring('Exception: '.length)
        : text;
  }
}
