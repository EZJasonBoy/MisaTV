#include "libmpv_player.h"

#include <mpv/client.h>
#include <mpv/render.h>

#include <algorithm>
#include <atomic>
#include <clocale>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

// The GTK thread owns players and dispatches messages. Flutter pulls pixels
// on the raster thread. The texture outlives any in-flight copy_pixels call.
namespace {
struct Surface {
  std::mutex mutex;
  mpv_render_context* renderer = nullptr;
  std::vector<uint8_t> pixels;
  int width = 0;
  int height = 0;
};

G_DECLARE_FINAL_TYPE(MisaTexture, misa_texture, MISA, TEXTURE, FlPixelBufferTexture)
struct _MisaTexture {
  FlPixelBufferTexture parent_instance;
  Surface* surface;
};
G_DEFINE_TYPE(MisaTexture, misa_texture, fl_pixel_buffer_texture_get_type())

gboolean CopyPixels(FlPixelBufferTexture* texture, const uint8_t** buffer,
                    uint32_t* width, uint32_t* height, GError**) {
  Surface& surface = *MISA_TEXTURE(texture)->surface;
  std::lock_guard<std::mutex> lock(surface.mutex);
  if (!surface.renderer || !surface.width || !surface.height) return FALSE;

  int size[] = {surface.width, surface.height};
  size_t stride = static_cast<size_t>(size[0]) * 4;
  surface.pixels.resize(stride * size[1]);
  char format[] = "rgb0";
  int block = 0;
  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_SW_SIZE, size},
      {MPV_RENDER_PARAM_SW_FORMAT, format},
      {MPV_RENDER_PARAM_SW_STRIDE, &stride},
      {MPV_RENDER_PARAM_SW_POINTER, surface.pixels.data()},
      {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block},
      {MPV_RENDER_PARAM_INVALID, nullptr}};
  mpv_render_context_update(surface.renderer);
  if (mpv_render_context_render(surface.renderer, params) < 0) return FALSE;
  // Flutter expects opaque RGBA with no row padding. rgb0's spare byte is
  // unspecified, and handing Flutter a padded stride skews odd-width videos.
  for (size_t i = 3; i < surface.pixels.size(); i += 4) surface.pixels[i] = 255;
  *buffer = surface.pixels.data();
  *width = size[0];
  *height = size[1];
  return TRUE;
}

void misa_texture_class_init(MisaTextureClass* klass) {
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels = CopyPixels;
  G_OBJECT_CLASS(klass)->finalize = [](GObject* obj) {
    delete MISA_TEXTURE(obj)->surface;
    G_OBJECT_CLASS(misa_texture_parent_class)->finalize(obj);
  };
}

void misa_texture_init(MisaTexture* self) { self->surface = new Surface(); }

struct Player {
  int64_t id;
  FlMethodChannel* channel;
  FlTextureRegistrar* registrar;
  mpv_handle* handle = nullptr;
  MisaTexture* texture = nullptr;
  bool registered = false;
  bool loaded = false;
  bool initialized = false;
  bool failed = false;
  bool completed = false;
  int source_width = 0;
  int source_height = 0;
  int64_t duration = 0;
  std::atomic<bool> dirty{false};
  guint timer = 0;

  Player(int64_t id, FlMethodChannel* channel, FlTextureRegistrar* registrar)
      : id(id), channel(channel), registrar(registrar) {}

  ~Player() {
    if (timer) g_source_remove(timer);
    if (texture) {
      if (registered)
        fl_texture_registrar_unregister_texture(registrar, FL_TEXTURE(texture));
      {
        Surface& surface = *texture->surface;
        std::lock_guard<std::mutex> lock(surface.mutex);
        if (surface.renderer) {
          mpv_render_context_set_update_callback(surface.renderer, nullptr, nullptr);
          mpv_render_context_free(surface.renderer);
          surface.renderer = nullptr;
        }
      }
      g_object_unref(texture);
    }
    if (handle) mpv_terminate_destroy(handle);
  }

  void Emit(const char* type, int code = 0) {
    g_autoptr(FlValue) args = fl_value_new_map();
    fl_value_set_string_take(args, "type", fl_value_new_string(type));
    fl_value_set_string_take(args, "playerId", fl_value_new_int(id));
    fl_value_set_string_take(args, "width", fl_value_new_int(source_width));
    fl_value_set_string_take(args, "height", fl_value_new_int(source_height));
    fl_value_set_string_take(args, "duration", fl_value_new_int(duration));
    fl_value_set_string_take(args, "code", fl_value_new_int(code));
    fl_method_channel_invoke_method(channel, "event", args, nullptr, nullptr, nullptr);
  }

  void Fail(int code) {
    if (!failed) Emit("error", code);
    failed = true;
  }

  void Complete() {
    if (failed || completed || !initialized) return;
    completed = true;
    Emit("completed");
  }

  void Refresh() {
    if (!loaded || failed) return;
    int64_t w = 0, h = 0;
    double seconds = 0;
    mpv_get_property(handle, "video-params/w", MPV_FORMAT_INT64, &w);
    mpv_get_property(handle, "video-params/h", MPV_FORMAT_INT64, &h);
    mpv_get_property(handle, "duration", MPV_FORMAT_DOUBLE, &seconds);
    const int64_t ms = seconds > 0 ? std::llround(seconds * 1000) : duration;
    if (w <= 0 || h <= 0) {
      w = source_width;
      h = source_height;
    }
    if (initialized && w == source_width && h == source_height && ms == duration)
      return;
    source_width = w;
    source_height = h;
    duration = ms;
    if (w > 0 && h > 0) {
      // Bound CPU uploads, never the media dimensions reported to Dart.
      const double scale = std::min(1.0, 1920.0 / std::max(w, h));
      Surface& surface = *texture->surface;
      std::lock_guard<std::mutex> lock(surface.mutex);
      surface.width = std::max(1, static_cast<int>(w * scale));
      surface.height = std::max(1, static_cast<int>(h * scale));
      dirty.store(true);
    }
    Emit(initialized ? "metadata" : "initialized");
    initialized = true;
  }

  void Poll() {
    for (int count = 0; count < 64 && !failed; ++count) {
      const mpv_event* event = mpv_wait_event(handle, 0);
      if (event->event_id == MPV_EVENT_NONE) break;
      switch (event->event_id) {
        case MPV_EVENT_FILE_LOADED:
          loaded = true;
          Refresh();
          break;
        case MPV_EVENT_VIDEO_RECONFIG:
          Refresh();
          break;
        case MPV_EVENT_COMMAND_REPLY:
          if (event->reply_userdata == 1 && event->error < 0) Fail(event->error);
          break;
        case MPV_EVENT_END_FILE: {
          const auto* end = static_cast<const mpv_event_end_file*>(event->data);
          if (end && end->reason == MPV_END_FILE_REASON_ERROR) Fail(end->error);
          if (end && end->reason == MPV_END_FILE_REASON_EOF) Complete();
          break;
        }
        case MPV_EVENT_SHUTDOWN:
          Fail(MPV_ERROR_UNINITIALIZED);
          break;
        case MPV_EVENT_PROPERTY_CHANGE: {
          const auto* prop = static_cast<const mpv_event_property*>(event->data);
          if (!prop || !prop->data) break;
          if (event->reply_userdata == 2) {
            Refresh();
          } else if (prop->format == MPV_FORMAT_FLAG && initialized) {
            const bool value = *static_cast<int*>(prop->data) != 0;
            if (event->reply_userdata == 3) {
              Emit(value ? "bufferingStart" : "bufferingEnd");
            } else if (event->reply_userdata == 4) {
              if (value) Complete();
              else completed = false;
            } else if (event->reply_userdata == 5) {
              Emit(value ? "paused" : "playing");
            }
          }
          break;
        }
        default:
          break;
      }
    }
    if (!failed && dirty.exchange(false) && source_width > 0)
      fl_texture_registrar_mark_texture_frame_available(registrar, FL_TEXTURE(texture));
  }

  bool Open(FlValue* args) {
    handle = mpv_create();
    if (!handle) return false;
    mpv_set_option_string(handle, "vo", "libmpv");
    mpv_set_option_string(handle, "terminal", "no");
    mpv_set_option_string(handle, "config", "no");
    mpv_set_option_string(handle, "osc", "no");
    mpv_set_option_string(handle, "osd-level", "0");
    mpv_set_option_string(handle, "input-default-bindings", "no");
    mpv_set_option_string(handle, "pause", "yes");
    mpv_set_option_string(handle, "keep-open", "yes");
    mpv_set_option_string(handle, "hwdec", "auto-copy");
    // Use a real string list. Joining headers with commas splits cookies,
    // dates and Accept values. Never log URLs or headers.
    FlValue* headers = fl_value_lookup_string(args, "headers");
    std::vector<std::string> lines;
    if (headers && fl_value_get_type(headers) == FL_VALUE_TYPE_MAP) {
      for (size_t i = 0; i < fl_value_get_length(headers); ++i) {
        const std::string key = fl_value_get_string(fl_value_get_map_key(headers, i));
        const std::string value = fl_value_get_string(fl_value_get_map_value(headers, i));
        if (key.empty() || key.find_first_of(":\r\n") != std::string::npos ||
            value.find_first_of("\r\n") != std::string::npos) return false;
        lines.push_back(key + ": " + value);
      }
    }
    if (!lines.empty()) {
      std::vector<mpv_node> items(lines.size());
      for (size_t i = 0; i < items.size(); ++i) {
        items[i].format = MPV_FORMAT_STRING;
        items[i].u.string = const_cast<char*>(lines[i].c_str());
      }
      mpv_node_list list{static_cast<int>(items.size()), items.data(), nullptr};
      mpv_node node{};
      node.format = MPV_FORMAT_NODE_ARRAY;
      node.u.list = &list;
      if (mpv_set_option(handle, "http-header-fields", MPV_FORMAT_NODE, &node) < 0)
        return false;
    }
    if (mpv_initialize(handle) < 0) return false;
    texture = MISA_TEXTURE(g_object_new(misa_texture_get_type(), nullptr));
    auto& renderer = texture->surface->renderer;
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, const_cast<char*>(MPV_RENDER_API_TYPE_SW)},
        {MPV_RENDER_PARAM_INVALID, nullptr}};
    if (mpv_render_context_create(&renderer, handle, params) < 0) return false;
    registered = fl_texture_registrar_register_texture(registrar, FL_TEXTURE(texture));
    if (!registered) return false;
    mpv_render_context_set_update_callback(renderer, [](void* data) {
      static_cast<Player*>(data)->dirty.store(true);
    }, this);
    mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE);
    mpv_observe_property(handle, 3, "paused-for-cache", MPV_FORMAT_FLAG);
    mpv_observe_property(handle, 4, "eof-reached", MPV_FORMAT_FLAG);
    mpv_observe_property(handle, 5, "pause", MPV_FORMAT_FLAG);
    const char* uri = fl_value_get_string(fl_value_lookup_string(args, "uri"));
    const char* load[] = {"loadfile", uri, "replace", nullptr};
    if (mpv_command_async(handle, 1, load) < 0) return false;
    timer = g_timeout_add(16, [](gpointer data) -> gboolean {
      static_cast<Player*>(data)->Poll();
      return G_SOURCE_CONTINUE;
    }, this);
    return true;
  }
};

struct Plugin {
  FlTextureRegistrar* registrar;
  std::unordered_map<int64_t, std::unique_ptr<Player>> players;

  explicit Plugin(FlTextureRegistrar* registrar)
      : registrar(FL_TEXTURE_REGISTRAR(g_object_ref(registrar))) {}
  ~Plugin() {
    players.clear();
    g_object_unref(registrar);
  }

  void Handle(FlMethodChannel* channel, FlMethodCall* call) {
    const std::string method = fl_method_call_get_name(call);
    FlValue* args = fl_method_call_get_args(call);
    const int64_t id = fl_value_get_int(fl_value_lookup_string(args, "playerId"));
    auto it = players.find(id);
    if (method == "create") {
      auto player = std::make_unique<Player>(id, channel, registrar);
      if (it != players.end() || !player->Open(args)) {
        fl_method_call_respond_error(call, "VideoError", "libmpv initialization failed",
                                     nullptr, nullptr);
        return;
      }
      const auto texture = fl_texture_get_id(FL_TEXTURE(player->texture));
      players.emplace(id, std::move(player));
      g_autoptr(FlValue) result = fl_value_new_int(texture);
      fl_method_call_respond_success(call, result, nullptr);
      return;
    }
    if (method == "dispose") {
      players.erase(id);
    } else if (it != players.end()) {
      auto* mpv = it->second->handle;
      if (method == "play" || method == "pause") {
        mpv_set_property_string(mpv, "pause", method == "pause" ? "yes" : "no");
      } else if (method == "setLooping") {
        const bool loop = fl_value_get_bool(fl_value_lookup_string(args, "looping"));
        mpv_set_property_string(mpv, "loop-file", loop ? "inf" : "no");
      } else if (method == "setVolume" || method == "setPlaybackSpeed") {
        const bool volume = method == "setVolume";
        double value = fl_value_get_float(fl_value_lookup_string(args, volume ? "volume" : "speed"));
        if (volume) value *= 100;
        mpv_set_property(mpv, volume ? "volume" : "speed", MPV_FORMAT_DOUBLE, &value);
      } else if (method == "seekTo") {
        const int64_t ms = fl_value_get_int(fl_value_lookup_string(args, "positionMs"));
        const std::string seconds = std::to_string(ms / 1000.0);
        const char* seek[] = {"seek", seconds.c_str(), "absolute", nullptr};
        mpv_command_async(mpv, 0, seek);
      } else if (method == "getPosition") {
        double pos = 0;
        mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &pos);
        g_autoptr(FlValue) result = fl_value_new_int(std::llround(std::max(pos, 0.0) * 1000));
        fl_method_call_respond_success(call, result, nullptr);
        return;
      } else {
        fl_method_call_respond_not_implemented(call, nullptr);
        return;
      }
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  }
};
}  // namespace

void libmpv_player_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  // GTK applies the user's locale on startup. libmpv expects "." for numbers.
  std::setlocale(LC_NUMERIC, "C");
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), "misa/libmpv", FL_METHOD_CODEC(codec));
  auto* plugin = new Plugin(fl_plugin_registrar_get_texture_registrar(registrar));
  fl_method_channel_set_method_call_handler(channel,
      [](FlMethodChannel* source, FlMethodCall* call, gpointer data) {
        static_cast<Plugin*>(data)->Handle(source, call);
      }, plugin, [](gpointer data) { delete static_cast<Plugin*>(data); });
}
