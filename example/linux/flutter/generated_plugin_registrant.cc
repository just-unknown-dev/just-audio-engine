//
//  Generated file. Do not edit.
//

// clang-format off

#include "generated_plugin_registrant.h"

#include <just_audio_engine/just_audio_engine_plugin.h>

void fl_register_plugins(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) just_audio_engine_registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "JustAudioEnginePlugin");
  just_audio_engine_plugin_register_with_registrar(just_audio_engine_registrar);
}
