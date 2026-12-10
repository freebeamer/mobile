import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../data/models/garage_account.dart';
import '../cubits/garage_account_cubit.dart';

/// Sign in to the garage server and pick the vehicle on the bench. Live
/// sessions streamed while a vehicle is selected are recorded against it.
class GarageScreen extends StatefulWidget {
  const GarageScreen({super.key});

  @override
  State<GarageScreen> createState() => _GarageScreenState();
}

class _GarageScreenState extends State<GarageScreen> {
  final _server = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _search = TextEditingController();
  bool _changingVehicle = false;

  @override
  void initState() {
    super.initState();
    final cubit = context.read<GarageAccountCubit>();
    final account = cubit.state.account;
    if (account != null) {
      _server.text = account.server;
      _username.text = account.username;
      cubit.search('');
    }
  }

  @override
  void dispose() {
    _server.dispose();
    _username.dispose();
    _password.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _signIn(GarageAccountCubit cubit) async {
    final password = _password.text;
    _password.clear();
    if (await cubit.signIn(_server.text, _username.text, password)) {
      await cubit.search('');
    }
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<GarageAccountCubit, GarageAccountState>(
      builder: (context, state) {
        final cubit = context.read<GarageAccountCubit>();
        final account = state.account;
        return Scaffold(
          appBar: AppBar(title: const Text('Garage')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (state.error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(state.error!,
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                ),
              if (account != null)
                ..._signedIn(context, cubit, state, account)
              else if (state.choices.isNotEmpty)
                ..._choices(cubit, state)
              else
                ..._signInForm(cubit, state),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _signInForm(
          GarageAccountCubit cubit, GarageAccountState state) =>
      [
        const Text(
            'Sign in with your garage account to record live sessions against a vehicle.'),
        TextField(
          controller: _server,
          decoration: const InputDecoration(
              labelText: 'Garage server', hintText: 'shop.example.com'),
          keyboardType: TextInputType.url,
          autocorrect: false,
        ),
        TextField(
          controller: _username,
          decoration: const InputDecoration(labelText: 'Username'),
          autocorrect: false,
        ),
        TextField(
          controller: _password,
          decoration: const InputDecoration(labelText: 'Password'),
          obscureText: true,
          onSubmitted: (_) => _signIn(cubit),
        ),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: state.busy ? null : () => _signIn(cubit),
          child: const Text('Sign in'),
        ),
      ];

  List<Widget> _choices(GarageAccountCubit cubit, GarageAccountState state) => [
        const Text('Your account belongs to several garages. Which one?'),
        const SizedBox(height: 8),
        for (final choice in state.choices)
          Card(
            child: ListTile(
              title: Text(choice.garageId),
              subtitle: Text(choice.role),
              onTap:
                  state.busy ? null : () => cubit.chooseGarage(choice.garageId),
            ),
          ),
        TextButton(onPressed: cubit.cancelChoice, child: const Text('Cancel')),
      ];

  List<Widget> _signedIn(BuildContext context, GarageAccountCubit cubit,
      GarageAccountState state, GarageAccount account) {
    final vehicle = account.vehicle;
    return [
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text('Signed in as ${account.username}'),
        subtitle: Text(account.garageName.isNotEmpty
            ? '${account.garageName} · ${account.server}'
            : account.server),
        trailing:
            TextButton(onPressed: cubit.signOut, child: const Text('Sign out')),
      ),
      const Divider(),
      Text('Vehicle', style: Theme.of(context).textTheme.titleMedium),
      if (vehicle != null && !_changingVehicle) ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text('Working on ${vehicle.label}'),
          subtitle: Text(_describe(vehicle)),
        ),
        Row(children: [
          TextButton(
              onPressed: () => setState(() => _changingVehicle = true),
              child: const Text('Change vehicle')),
          TextButton(
              onPressed: () => cubit.select(null),
              child: const Text("Don't record to a vehicle")),
        ]),
      ] else ...[
        const Text(
            'Live sessions are recorded against the vehicle you pick here.'),
        TextField(
          controller: _search,
          decoration: const InputDecoration(
              labelText: 'Search', hintText: 'label, make, model or VIN'),
          onChanged: cubit.search,
        ),
        if (state.busy) const LinearProgressIndicator(),
        if (!state.busy && state.vehicles.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('No vehicles found.'),
          ),
        for (final v in state.vehicles)
          Card(
            child: ListTile(
              title: Text(v.label),
              subtitle: Text(_describe(v)),
              onTap: () async {
                await cubit.select(v);
                if (mounted) setState(() => _changingVehicle = false);
              },
            ),
          ),
      ],
    ];
  }

  static String _describe(VehicleSummary v) => [
        [v.year?.toString() ?? '', v.make, v.model]
            .where((s) => s.isNotEmpty)
            .join(' '),
        v.ecuFamily,
        v.installedSoftware,
        v.vin,
      ].where((s) => s.isNotEmpty).join(' · ');
}
