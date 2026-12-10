import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../data/models/garage_account.dart';
import '../../domain/repositories/garage_account_repository.dart';

class GarageAccountState extends Equatable {
  final GarageAccount? account;
  final bool busy;
  final String? error;

  /// Set when the account belongs to several garages: pick one, then
  /// sign in again with it (the password is only kept until then).
  final List<GarageChoice> choices;
  final List<VehicleSummary> vehicles;
  const GarageAccountState(
      {this.account,
      this.busy = false,
      this.error,
      this.choices = const [],
      this.vehicles = const []});

  bool get signedIn => account != null;

  GarageAccountState copyWith(
          {GarageAccount? account,
          bool clearAccount = false,
          bool? busy,
          String? error,
          bool clearError = false,
          List<GarageChoice>? choices,
          List<VehicleSummary>? vehicles}) =>
      GarageAccountState(
        account: clearAccount ? null : (account ?? this.account),
        busy: busy ?? this.busy,
        error: clearError ? null : (error ?? this.error),
        choices: choices ?? this.choices,
        vehicles: vehicles ?? this.vehicles,
      );

  @override
  List<Object?> get props => [account, busy, error, choices, vehicles];
}

/// Sign-in and the vehicle picker. Live sessions themselves are started
/// by ConnectionCubit through the same repository.
class GarageAccountCubit extends Cubit<GarageAccountState> {
  final IGarageAccountRepository _repository;
  ({String server, String username, String password})? _pending;

  GarageAccountCubit(this._repository) : super(const GarageAccountState());

  Future<void> load() async {
    final account = await _repository.restore();
    if (!isClosed) emit(state.copyWith(account: account));
  }

  Future<bool> signIn(String server, String username, String password,
      {String garageId = ''}) async {
    emit(state.copyWith(busy: true, clearError: true));
    try {
      final account = await _repository.signIn(
          server: server,
          username: username,
          password: password,
          garageId: garageId);
      _pending = null;
      emit(GarageAccountState(account: account));
      return true;
    } on GarageChoiceRequired catch (e) {
      _pending = (server: server, username: username, password: password);
      emit(state.copyWith(busy: false, choices: e.choices));
    } catch (e) {
      emit(state.copyWith(busy: false, error: '$e', choices: const []));
    }
    return false;
  }

  Future<bool> chooseGarage(String garageId) async {
    final pending = _pending;
    if (pending == null) return false;
    return signIn(pending.server, pending.username, pending.password,
        garageId: garageId);
  }

  void cancelChoice() {
    _pending = null;
    emit(state.copyWith(choices: const []));
  }

  Future<void> signOut() async {
    await _repository.signOut();
    emit(const GarageAccountState());
  }

  Future<void> search(String query) async {
    emit(state.copyWith(busy: true, clearError: true));
    try {
      final vehicles = await _repository.vehicles(query);
      if (!isClosed) emit(state.copyWith(busy: false, vehicles: vehicles));
    } on GarageSessionExpired catch (e) {
      if (!isClosed) {
        emit(GarageAccountState(error: e.toString()));
      }
    } catch (e) {
      if (!isClosed) emit(state.copyWith(busy: false, error: '$e'));
    }
  }

  Future<void> select(VehicleSummary? vehicle) async {
    final account = await _repository.selectVehicle(vehicle);
    if (!isClosed) emit(state.copyWith(account: account));
  }

  @override
  Future<void> close() {
    _pending = null;
    return super.close();
  }
}
