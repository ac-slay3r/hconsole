import 'build_features.dart';

/// Selects the distribution variant at build time.
const String kHermesFlavor = String.fromEnvironment(
  'HERMES_FLAVOR',
  defaultValue: 'full',
);

/// Managed Termux setup must have a Gateway-backed implementation before any
/// flavor can enable it. The legacy flavor flag cannot override that limit.
const bool kLocalAgentEnabled =
    bool.fromEnvironment('HERMES_LOCAL_AGENT', defaultValue: false) &&
    kHermesFlavor != 'play' &&
    kManagedTermuxAgentEnabled;

/// ¿Está habilitado el modo conversación por voz (VoiceStage/sesión continua)?
///
/// Forma parte del producto en todas las variantes. El define negativo permite
/// construir rápidamente una candidata de rollback sin mantener dos ramas ni
/// ocultar el dictado o la lectura puntual de respuestas:
///   --dart-define=HERMES_DISABLE_VOICE_MODE=true
const bool kVoiceModeEnabled = !bool.fromEnvironment(
  'HERMES_DISABLE_VOICE_MODE',
  defaultValue: false,
);

/// Harness de audio reproducible para QA: fuerza Sherpa + ONNX y desactiva las
/// optimizaciones experimentales, pero ya no gobierna la disponibilidad del
/// producto ni su notificación.
bool voiceQaHarnessAllowed({required String flavor, required bool requested}) =>
    flavor == 'qa' && requested;

const bool kVoiceQaHarnessEnabled =
    kHermesFlavor == 'qa' &&
    bool.fromEnvironment('HERMES_VOICE_FGS_SPIKE', defaultValue: false);

/// Gate efectivo. QA puede conservar el arnés aunque se pruebe expresamente un
/// build de rollback; Play/full obedecen el kill-switch anterior.
const bool kVoiceRuntimeEnabled = kVoiceModeEnabled || kVoiceQaHarnessEnabled;

/// Solo una sesión activa cuyo usuario eligió expresamente continuidad con la
/// pantalla bloqueada necesita sostener el foreground service de micrófono.
bool voiceRuntimeNeedsForeground({
  required bool active,
  required bool continueWhenLocked,
}) => active && continueWhenLocked;
