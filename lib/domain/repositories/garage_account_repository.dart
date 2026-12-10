import '../../data/models/garage_account.dart';

/// The technician signed in on this phone, and the vehicle they're
/// working on. Live sessions started for that vehicle record every
/// reading the phone streams against it, with this technician.
abstract class IGarageAccountRepository {
  /// The saved sign-in, or null. An expired one is forgotten.
  Future<GarageAccount?> restore();

  /// Throws [GarageChoiceRequired] when the account belongs to several
  /// garages and [garageId] is empty; nothing is saved until one is chosen.
  Future<GarageAccount> signIn(
      {required String server,
      required String username,
      required String password,
      String garageId = ''});

  Future<void> signOut();

  /// The garage's vehicles matching [query] (label, make, model, VIN).
  Future<List<VehicleSummary>> vehicles(String query);

  /// Sets (or with null clears) the vehicle live sessions are recorded for.
  Future<GarageAccount> selectVehicle(VehicleSummary? vehicle);

  /// Starts a live session for the selected vehicle, or returns null when
  /// none is selected or nobody is signed in.
  Future<LiveSessionStart?> startLiveSession();

  Future<void> endLiveSession(LiveSessionStart session);
}
