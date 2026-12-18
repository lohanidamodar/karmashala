import 'package:test/test.dart';
import 'package:agent_cli/src/agents/domain/agent_permission_support.dart';
import 'package:agent_cli/src/agents/domain/agent_registry.dart';
import 'package:agent_cli/src/permissions/permission_risk.dart';

/// The declared permission vocabularies, held to what the binaries said.
///
/// These are goldens on purpose. Every argument list here was read off a CLI on
/// this machine, and the failure this file exists to catch is the one no other
/// test can: a flag asserted against a string literal that is itself the
/// mistake. When a CLI changes, this file changes with the descriptor and the
/// evidence string beside it says which version it was re-read from.
void main() {
  final registry = AgentRegistry.builtIn;
  AgentPermissionSupport supportFor(String id) =>
      registry.byId(id)!.launch.permission;

  group('every declared agent', () {
    // *Declared* is the word: a registry-only agent may carry an unknown
    // permission vocabulary, because nobody has read its modes off the binary.
    // A golden over what nobody has looked at would be the fabrication this
    // file exists to catch.
    for (final descriptor in registry.descriptors.where(
      (d) => d.launch.permission.isKnown,
    )) {
      final support = descriptor.launch.permission;

      test('${descriptor.id} declares its evidence', () {
        expect(support.isKnown, isTrue);
        expect(support.evidence, isNotEmpty);
        for (final axis in support.axes) {
          expect(axis.values, isNotEmpty, reason: '${axis.id} has no values');
          for (final value in axis.values) {
            expect(
              value.evidence,
              isNotEmpty,
              reason:
                  '${descriptor.id}/${axis.id}/${value.id} claims a mode '
                  'without saying where it was read',
            );
          }
        }
      });

      test('${descriptor.id} never defaults to something dangerous', () {
        // Architecture constraint 12, asserted rather than reviewed.
        expect(
          support.isDangerous(support.defaultSelection),
          isFalse,
          reason: '${descriptor.id} would start sessions in a bypass',
        );
        for (final axis in support.axes) {
          expect(
            axis.valueFor(axis.defaultValueId),
            isNotNull,
            reason: '${axis.id} defaults to a value it does not declare',
          );
        }
      });

      test('${descriptor.id} orders every axis safest-first', () {
        for (final axis in support.axes) {
          final permits = [for (final v in axis.values) v.permits.index];
          final sorted = [...permits]..sort();
          expect(
            permits,
            sorted,
            reason:
                '${axis.id} lists a more permissive value before a safer '
                'one; the order is what every picker renders',
          );
        }
      });
    }
  });

  group('Claude Code', () {
    final support = supportFor('claudeCode');

    test('has all six modes the CLI enforces', () {
      // `claude --permission-mode bogus --help` on 2.1.245 and 2.1.259:
      // "Allowed choices are acceptEdits, auto, bypassPermissions, manual,
      // dontAsk, plan."
      expect(
        [for (final v in support.axes.single.values) v.id],
        [
          'plan',
          'dontAsk',
          'manual',
          'acceptEdits',
          'auto',
          'bypassPermissions',
        ],
      );
    });

    test('asks for each one by name', () {
      for (final value in support.axes.single.values) {
        expect(value.arguments, ['--permission-mode', value.id]);
      }
    });

    test('defaults to manual, not to passing nothing', () {
      // Passing no flag is not the same thing: 2.1.228+ starts Pro/Max/Team
      // sessions in `auto`, so the safe mode has to be named.
      expect(support.defaultSelection.valueFor('mode'), 'manual');
      expect(support.argumentsFor(support.defaultSelection), [
        '--permission-mode',
        'manual',
      ]);
    });
  });

  group('Codex', () {
    final support = supportFor('codex');
    PermissionSelection mode(String id) => PermissionSelection({'mode': id});

    test('offers the four modes Codex itself offers, in its order', () {
      // codex-cli 0.166.0's /permissions and the Codex app's composer
      // dropdown: Read only, Ask for approval, Approve for me, Full access.
      final axis = support.axes.single;
      expect(axis.id, 'mode');
      expect(
        [for (final v in axis.values) (v.id, v.label)],
        [
          ('read-only', 'Read only'),
          ('workspace-write', 'Ask for approval'),
          ('auto', 'Approve for me'),
          ('agent-full-access', 'Full access'),
        ],
      );
      expect(axis.defaultValueId, 'workspace-write');
    });

    test('asks for each mode with the flags Codex documents for it', () {
      expect(support.argumentsFor(mode('read-only')), [
        '--sandbox',
        'read-only',
        '--ask-for-approval',
        'on-request',
      ]);
      // The default keeps the exact argument list every stored Codex session
      // was migrated onto in v35.
      expect(support.argumentsFor(mode('workspace-write')), [
        '--sandbox',
        'workspace-write',
        '--ask-for-approval',
        'on-request',
      ]);
      // A whole mode of its own: clap refuses it beside --sandbox or
      // --ask-for-approval.
      expect(support.argumentsFor(mode('auto')), ['--approve-for-me']);
      expect(support.argumentsFor(mode('agent-full-access')), [
        '--sandbox',
        'danger-full-access',
        '--ask-for-approval',
        'never',
      ]);
    });

    test('rates each mode by what it lets through', () {
      expect(support.riskOf(mode('read-only')), PermissionRisk.readOnly);
      expect(
        support.riskOf(mode('workspace-write')),
        PermissionRisk.acceptEdits,
      );
      expect(support.riskOf(mode('auto')), PermissionRisk.autoRun);
      expect(support.riskOf(mode('agent-full-access')), PermissionRisk.bypass);
      expect(support.isDangerous(mode('agent-full-access')), isTrue);
      expect(support.isDangerous(mode('auto')), isFalse);
    });

    test('has no "ask before anything" left, and does not pretend to', () {
      // `untrusted` is retired. A handoff has to fall to read-only and say so
      // rather than claim an ask-every-time Codex cannot do.
      final rungs = [for (final s in support.selections()) support.riskOf(s)];
      expect(rungs, isNot(contains(PermissionRisk.ask)));
      expect(rungs, contains(PermissionRisk.readOnly));
    });

    test('reads every sandbox and approval pair it used to store', () {
      // Rows and settings written before Codex's own modes were adopted hold
      // the old two-axis form. Each maps to the current mode that keeps its
      // sandbox, never to a wider one, and none is dropped to the default.
      const old = {
        'approval=on-request;sandbox=read-only': 'mode=read-only',
        'approval=never;sandbox=read-only': 'mode=read-only',
        'approval=on-request;sandbox=workspace-write': 'mode=workspace-write',
        // Codex's "Agent" mode; Codex's own picker called it identical to
        // the default, so it does not become Approve for me.
        'approval=never;sandbox=workspace-write': 'mode=workspace-write',
        'approval=on-request;sandbox=danger-full-access':
            'mode=agent-full-access',
        'approval=never;sandbox=danger-full-access': 'mode=agent-full-access',
        'approval=on-request;sandbox=bypass-all': 'mode=agent-full-access',
        'approval=never;sandbox=bypass-all': 'mode=agent-full-access',
        'sandbox=bypass-all': 'mode=agent-full-access',
      };
      for (final entry in old.entries) {
        final resolved = support.resolveStored(entry.key);
        expect(resolved.canonical, entry.value, reason: entry.key);
        expect(support.unknownAxes(resolved), isEmpty, reason: entry.key);
        // Every path that reads a row parses and normalises it, not only
        // resolveStored.
        expect(
          support.normalise(PermissionSelection.parse(entry.key)).canonical,
          entry.value,
          reason: entry.key,
        );
      }
    });
  });

  group('Codex chat', () {
    final support = supportFor('codex-acp');

    test('offers the same four modes, by the same ids as the terminal', () {
      final terminal = supportFor('codex').axes.single;
      final axis = support.axes.single;
      expect(
        [for (final v in axis.values) (v.id, v.label, v.permits)],
        [for (final v in terminal.values) (v.id, v.label, v.permits)],
      );
      expect(axis.defaultValueId, terminal.defaultValueId);
    });

    test('reads the retired Agent mode as Ask for approval', () {
      expect(
        support.resolveStored('mode=agent').canonical,
        'mode=workspace-write',
      );
      expect(
        support.normalise(const PermissionSelection({'mode': 'agent'})),
        const PermissionSelection({'mode': 'workspace-write'}),
      );
      expect(
        support.unknownAxes(const PermissionSelection({'mode': 'agent'})),
        isEmpty,
      );
    });
  });

  group('two axes that compose', () {
    // No shipped agent has two axes any more; the machinery stays, held to a
    // synthetic pair shaped like Codex's old sandbox and approval flags.
    const support = AgentPermissionSupport.axes(
      evidence: 'synthetic',
      axes: [
        AgentPermissionAxis(
          id: 'sandbox',
          label: 'Sandbox',
          description: '',
          defaultValueId: 'workspace-write',
          values: [
            AgentPermissionValue(
              id: 'read-only',
              label: 'Read-only',
              shortLabel: 'Read-only',
              description: '',
              arguments: ['--sandbox', 'read-only'],
              permits: PermissionRisk.readOnly,
              evidence: 'synthetic',
            ),
            AgentPermissionValue(
              id: 'workspace-write',
              label: 'Workspace',
              shortLabel: 'Workspace',
              description: '',
              arguments: ['--sandbox', 'workspace-write'],
              permits: PermissionRisk.acceptEdits,
              evidence: 'synthetic',
            ),
            AgentPermissionValue(
              id: 'danger-full-access',
              label: 'No sandbox',
              shortLabel: 'No sandbox',
              description: '',
              arguments: ['--sandbox', 'danger-full-access'],
              permits: PermissionRisk.bypass,
              evidence: 'synthetic',
            ),
            AgentPermissionValue(
              id: 'bypass-all',
              label: 'Bypass',
              shortLabel: 'Bypass',
              description: '',
              arguments: ['--bypass'],
              permits: PermissionRisk.bypass,
              isDangerous: true,
              supersedes: ['approval'],
              evidence: 'synthetic',
            ),
          ],
        ),
        AgentPermissionAxis(
          id: 'approval',
          label: 'Approval',
          description: '',
          defaultValueId: 'on-request',
          values: [
            AgentPermissionValue(
              id: 'on-request',
              label: 'On request',
              shortLabel: 'On request',
              description: '',
              arguments: ['--ask', 'on-request'],
              permits: PermissionRisk.bypass,
              evidence: 'synthetic',
            ),
            AgentPermissionValue(
              id: 'never',
              label: 'Never',
              shortLabel: 'Never',
              description: '',
              arguments: ['--ask', 'never'],
              permits: PermissionRisk.bypass,
              evidence: 'synthetic',
            ),
          ],
        ),
      ],
    );
    PermissionSelection pick(String sandbox, String approval) =>
        PermissionSelection({'sandbox': sandbox, 'approval': approval});

    test('composes the two by min, not max', () {
      expect(
        support.riskOf(pick('read-only', 'never')),
        PermissionRisk.readOnly,
      );
      expect(
        support.riskOf(pick('workspace-write', 'on-request')),
        PermissionRisk.acceptEdits,
      );
      expect(
        support.riskOf(pick('danger-full-access', 'never')),
        PermissionRisk.bypass,
      );
    });

    test('a superseding value drops the other axis', () {
      final selection = pick('bypass-all', 'never');
      expect(support.argumentsFor(selection), ['--bypass']);
      expect(support.isDangerous(selection), isTrue);
      expect(
        support.normalise(pick('bypass-all', 'never')),
        support.normalise(pick('bypass-all', 'on-request')),
      );
    });

    test(
      'a dangerous combination of two ordinary picks is still dangerous',
      () {
        expect(
          support.isDangerous(pick('danger-full-access', 'never')),
          isTrue,
        );
        expect(
          support.isDangerous(pick('workspace-write', 'on-request')),
          isFalse,
        );
      },
    );

    test('enumerates 7 selections, not 8', () {
      expect(support.selections(), hasLength(7));
    });
  });

  group('Antigravity', () {
    final support = supportFor('antigravity');

    test('has plan mode, and its ask is the unflagged behaviour', () {
      expect(
        [for (final v in support.axes.single.values) v.id],
        ['plan', 'prompt', 'accept-edits', 'auto', 'skip-permissions'],
      );
      expect(support.argumentsFor(support.defaultSelection), isEmpty);
    });

    test('asks for the modes agy --help names', () {
      final axis = support.axes.single;
      expect(axis.valueFor('plan')!.arguments, ['--mode', 'plan']);
      expect(axis.valueFor('accept-edits')!.arguments, [
        '--mode',
        'accept-edits',
      ]);
      expect(axis.valueFor('auto')!.arguments, ['--mode', 'auto']);
      expect(axis.valueFor('skip-permissions')!.arguments, [
        '--dangerously-skip-permissions',
      ]);
    });
  });

  group('an agent nobody has established', () {
    const support = AgentPermissionSupport.unknown();

    test('offers nothing and claims nothing', () {
      expect(support.isKnown, isFalse);
      expect(support.selections(), isEmpty);
      expect(support.argumentsFor(null), isEmpty);
      // Not `ask`: a rung would be a claim about an unverified default.
      expect(support.riskOf(null), isNull);
      expect(support.isDangerous(null), isFalse);
    });
  });

  group('"enforce nothing" is not "use the default"', () {
    final support = supportFor('claudeCode');

    test('an empty selection passes no flags and survives a round trip', () {
      // The two states look alike and must never behave alike. A *null*
      // selection means "nobody chose, use the declared default" and does pass
      // flags; an *empty* one is the carry rule's answer when every mode an
      // agent has is more permissive than what the user asked for, and passing
      // the default there would silently widen the very case the rule narrows.
      expect(support.argumentsFor(null), isNotEmpty);
      expect(support.argumentsFor(PermissionSelection.empty), isEmpty);
      expect(support.riskOf(PermissionSelection.empty), isNull);
      expect(support.isDangerous(PermissionSelection.empty), isFalse);
      // Through a session row / the settings file / the wire and back.
      expect(PermissionSelection.empty.canonical, 'none');
      expect(
        PermissionSelection.parse(PermissionSelection.empty.canonical),
        PermissionSelection.empty,
      );
      expect(
        support.resolveStored(PermissionSelection.empty.canonical),
        PermissionSelection.empty,
      );
      // And a genuinely absent preference still resolves to the default.
      expect(support.resolveStored(null), support.defaultSelection);
    });
  });

  group('legacy names written before v35', () {
    test('every agent translates all three, matching the v35 migration', () {
      // The migration rewrites session rows; this table is what reads a
      // settings file, which no SQL touches. They must agree.
      const expected = {
        'claudeCode': {
          'ask': 'mode=manual',
          'acceptEdits': 'mode=acceptEdits',
          'bypass': 'mode=bypassPermissions',
        },
        'antigravity': {
          'ask': 'mode=prompt',
          'acceptEdits': 'mode=accept-edits',
          'bypass': 'mode=skip-permissions',
        },
        'codex': {
          'ask': 'mode=workspace-write',
          'acceptEdits': 'mode=workspace-write',
          'bypass': 'mode=agent-full-access',
        },
      };
      for (final entry in expected.entries) {
        final support = supportFor(entry.key);
        for (final legacy in entry.value.keys) {
          expect(
            support.legacyAliases[legacy],
            entry.value[legacy],
            reason: '${entry.key}/$legacy',
          );
          expect(
            support.resolveStored(legacy).canonical,
            entry.value[legacy],
            reason: '${entry.key}/$legacy',
          );
        }
      }
    });

    test('every value the v35 migration writes is one the descriptor '
        'actually declares', () {
      // The migration writes canonical strings by hand (karmashala_store's
      // permission_selection_migration_test.dart pins which); this is what
      // stops them drifting from the axes those strings have to resolve
      // against.
      // Codex's v35 strings are its old two-axis form, which it now reads as
      // one of its own modes.
      for (final (agentId, stored, resolved) in [
        ('claudeCode', 'mode=acceptEdits', 'mode=acceptEdits'),
        (
          'codex',
          'approval=on-request;sandbox=bypass-all',
          'mode=agent-full-access',
        ),
        (
          'codex',
          'approval=on-request;sandbox=workspace-write',
          'mode=workspace-write',
        ),
        ('antigravity', 'mode=accept-edits', 'mode=accept-edits'),
      ]) {
        final support = supportFor(agentId);
        expect(
          support.resolveStored(stored).canonical,
          resolved,
          reason: '$agentId stored $stored, which does not resolve',
        );
        expect(support.unknownAxes(support.resolveStored(stored)), isEmpty);
      }
    });

    test('Claude Code and Antigravity keep their exact old flags', () {
      // Argument-preserving for two of the three: no migrated session's
      // command line changes by a character.
      final claude = supportFor('claudeCode');
      expect(claude.argumentsFor(claude.resolveStored('ask')), [
        '--permission-mode',
        'manual',
      ]);
      expect(claude.argumentsFor(claude.resolveStored('bypass')), [
        '--permission-mode',
        'bypassPermissions',
      ]);
      final agy = supportFor('antigravity');
      expect(agy.argumentsFor(agy.resolveStored('ask')), isEmpty);
      expect(agy.argumentsFor(agy.resolveStored('acceptEdits')), [
        '--mode',
        'accept-edits',
      ]);
    });

    test('Codex ask gains a sandbox flag, and bypass is Full access', () {
      // Ask used to send only `--ask-for-approval on-request`, which the old
      // descriptor itself documented as not being an ask-every-time.
      final codex = supportFor('codex');
      expect(codex.argumentsFor(codex.resolveStored('ask')), [
        '--sandbox',
        'workspace-write',
        '--ask-for-approval',
        'on-request',
      ]);
      // What --dangerously-bypass-approvals-and-sandbox set, spelled the way
      // Codex's own Full access sets it.
      expect(codex.argumentsFor(codex.resolveStored('bypass')), [
        '--sandbox',
        'danger-full-access',
        '--ask-for-approval',
        'never',
      ]);
    });
  });

  group('PermissionSelection', () {
    test('round-trips through its canonical form', () {
      const selection = PermissionSelection({
        'sandbox': 'workspace-write',
        'approval': 'on-request',
      });
      expect(
        selection.canonical,
        'approval=on-request;sandbox=workspace-write',
      );
      expect(PermissionSelection.parse(selection.canonical), selection);
    });

    test('refuses malformed input rather than inventing a selection', () {
      expect(PermissionSelection.parse(null), isNull);
      expect(PermissionSelection.parse(''), isNull);
      expect(PermissionSelection.parse('nonsense'), isNull);
      expect(PermissionSelection.parse('=value'), isNull);
      expect(PermissionSelection.parse('axis='), isNull);
    });

    test('an unrecognised value is reported, not silently swapped', () {
      final support = supportFor('claudeCode');
      const stored = PermissionSelection({'mode': 'somethingNewer'});
      expect(support.unknownAxes(stored), ['mode']);
      expect(support.normalise(stored).valueFor('mode'), 'manual');
    });
  });
}
