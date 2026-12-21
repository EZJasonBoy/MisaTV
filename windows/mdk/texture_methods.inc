    if (method_call.method_name() == "MisaTextureStats") {
      const auto* id = std::get_if<int64_t>(method_call.arguments());
      const auto* shortId = std::get_if<int32_t>(method_call.arguments());
      if (!id && !shortId) {
        result->Success();
        return;
      }
      const auto it = players_.find(id ? *id : *shortId);
      if (it == players_.end()) {
        result->Success();
        return;
      }
      result->Success(static_cast<TexturePlayer*>(it->second.get())->snapshot());
      return;
    }
