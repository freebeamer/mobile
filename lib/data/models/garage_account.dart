import 'package:equatable/equatable.dart';

import 'telemetry_session.dart';

/// A garage server's public service URLs, from its
/// `/.well-known/freebeamer` document.
class GarageServices extends Equatable {
  final String auth;
  final String accounts;
  final String garage;
  final String vehicles;
  final String relay;
  const GarageServices(
      {this.auth = '',
      this.accounts = '',
      this.garage = '',
      this.vehicles = '',
      this.relay = ''});

  factory GarageServices.fromJson(Map<String, dynamic> json) => GarageServices(
        auth: json['auth'] as String? ?? '',
        accounts: json['accounts'] as String? ?? '',
        garage: json['garage'] as String? ?? '',
        vehicles: json['vehicles'] as String? ?? '',
        relay: json['relay'] as String? ?? '',
      );
  Map<String, dynamic> toJson() => {
        'auth': auth,
        'accounts': accounts,
        'garage': garage,
        'vehicles': vehicles,
        'relay': relay,
      };
  @override
  List<Object?> get props => [auth, accounts, garage, vehicles, relay];
}

/// A registered vehicle as the picker shows it. The VIN is personal data:
/// shown to the signed-in garage member, never logged.
class VehicleSummary extends Equatable {
  final String id;
  final String label;
  final String make;
  final String model;
  final int? year;
  final String vin;
  final String engine;
  final String installedSoftware;
  final String ecuFamily;
  const VehicleSummary({
    required this.id,
    required this.label,
    this.make = '',
    this.model = '',
    this.year,
    this.vin = '',
    this.engine = '',
    this.installedSoftware = '',
    this.ecuFamily = '',
  });

  /// From the vehicles service's JSON.
  factory VehicleSummary.fromApi(Map<String, dynamic> json) => VehicleSummary(
        id: json['id'] as String,
        label: json['label'] as String? ?? '',
        make: json['make'] as String? ?? '',
        model: json['model'] as String? ?? '',
        year: json['year'] as int?,
        vin: json['vin'] as String? ?? '',
        engine: json['engine'] as String? ?? '',
        installedSoftware: json['installed_software'] as String? ?? '',
        ecuFamily: (json['ecu_model'] as Map<String, dynamic>?)?['family']
                as String? ??
            '',
      );

  /// As stored on the phone.
  factory VehicleSummary.fromJson(Map<String, dynamic> json) => VehicleSummary(
        id: json['id'] as String,
        label: json['label'] as String? ?? '',
        make: json['make'] as String? ?? '',
        model: json['model'] as String? ?? '',
        year: json['year'] as int?,
        vin: json['vin'] as String? ?? '',
        engine: json['engine'] as String? ?? '',
        installedSoftware: json['installed_software'] as String? ?? '',
        ecuFamily: json['ecu_family'] as String? ?? '',
      );
  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'make': make,
        'model': model,
        if (year != null) 'year': year,
        'vin': vin,
        'engine': engine,
        'installed_software': installedSoftware,
        'ecu_family': ecuFamily,
      };
  @override
  List<Object?> get props =>
      [id, label, make, model, year, vin, engine, installedSoftware, ecuFamily];
}

/// The technician signed in on this phone. The session token (never the
/// password) is kept in secure storage.
class GarageAccount extends Equatable {
  final String server;
  final GarageServices services;
  final String username;
  final String sessionToken;
  final DateTime sessionExpiresAt;
  final String garageId;
  final String garageName;
  final VehicleSummary? vehicle;
  const GarageAccount({
    required this.server,
    required this.services,
    required this.username,
    required this.sessionToken,
    required this.sessionExpiresAt,
    required this.garageId,
    this.garageName = '',
    this.vehicle,
  });

  GarageAccount withVehicle(VehicleSummary? vehicle) => GarageAccount(
        server: server,
        services: services,
        username: username,
        sessionToken: sessionToken,
        sessionExpiresAt: sessionExpiresAt,
        garageId: garageId,
        garageName: garageName,
        vehicle: vehicle,
      );

  factory GarageAccount.fromJson(Map<String, dynamic> json) => GarageAccount(
        server: json['server'] as String,
        services:
            GarageServices.fromJson(json['services'] as Map<String, dynamic>),
        username: json['username'] as String,
        sessionToken: json['session_token'] as String,
        sessionExpiresAt: DateTime.parse(json['session_expires_at'] as String),
        garageId: json['garage_id'] as String,
        garageName: json['garage_name'] as String? ?? '',
        vehicle: json['vehicle'] == null
            ? null
            : VehicleSummary.fromJson(json['vehicle'] as Map<String, dynamic>),
      );
  Map<String, dynamic> toJson() => {
        'server': server,
        'services': services.toJson(),
        'username': username,
        'session_token': sessionToken,
        'session_expires_at': sessionExpiresAt.toUtc().toIso8601String(),
        'garage_id': garageId,
        'garage_name': garageName,
        if (vehicle != null) 'vehicle': vehicle!.toJson(),
      };
  @override
  List<Object?> get props => [
        server,
        services,
        username,
        sessionToken,
        sessionExpiresAt,
        garageId,
        garageName,
        vehicle
      ];
}

class GarageChoice extends Equatable {
  final String garageId;
  final String role;
  const GarageChoice({required this.garageId, required this.role});
  @override
  List<Object?> get props => [garageId, role];
}

/// A short-lived garage access token from the accounts service.
class AccessGrant {
  final String token;
  final DateTime expiresAt;
  final String garageId;
  final String role;
  final List<String> rights;
  const AccessGrant(
      {required this.token,
      required this.expiresAt,
      required this.garageId,
      required this.role,
      required this.rights});
}

/// A live session the vehicles service started: every sample carries
/// [telemetrySession], so the readings are recorded against the vehicle.
class LiveSessionStart extends Equatable {
  final String vehicleId;
  final String sessionId;
  final TelemetrySession telemetrySession;
  final List<String> warnings;
  const LiveSessionStart(
      {required this.vehicleId,
      required this.sessionId,
      required this.telemetrySession,
      this.warnings = const []});
  @override
  List<Object?> get props => [vehicleId, sessionId, telemetrySession, warnings];
}

/// A message meant for the technician.
class GarageAccountException implements Exception {
  final String message;
  const GarageAccountException(this.message);
  @override
  String toString() => message;
}

/// The account belongs to several garages; sign in again with one.
class GarageChoiceRequired implements Exception {
  final List<GarageChoice> choices;
  const GarageChoiceRequired(this.choices);
}

/// The session ended (expired or revoked): sign in again.
class GarageSessionExpired extends GarageAccountException {
  const GarageSessionExpired()
      : super('your sign-in has expired; sign in again');
}
