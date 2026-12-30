#ifndef MISATV_LIBMPV_PLAYER_H_
#define MISATV_LIBMPV_PLAYER_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS

void libmpv_player_plugin_register_with_registrar(FlPluginRegistrar* registrar);
gboolean libmpv_player_is_available();

G_END_DECLS

#endif  // MISATV_LIBMPV_PLAYER_H_
