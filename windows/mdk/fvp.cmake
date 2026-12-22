# Adapt only the two Windows translation units of the locked FVP.
# The inputs and the shared pub cache are never edited. Fail on upstream
# changes instead of silently building a partially instrumented renderer.
get_target_property(fvp_root fvp_plugin SOURCE_DIR)
get_target_property(fvp_sources fvp_plugin SOURCES)
set(probe_dir "${CMAKE_CURRENT_LIST_DIR}")
set(generated_dir "${CMAKE_CURRENT_BINARY_DIR}/misa_fvp")
file(MAKE_DIRECTORY "${generated_dir}")

function(misa_replace old new)
  string(FIND "${src}" "${old}" found)
  if(found EQUAL -1)
    message(FATAL_ERROR "FVP Windows bridge changed. Review windows/mdk/fvp.cmake for ${old}")
  endif()
  string(REPLACE "${old}" "${new}" src "${src}")
  set(src "${src}" PARENT_SCOPE)
endfunction()

foreach(part fvp_plugin callbacks)
  if(part STREQUAL "callbacks")
    set(input "../lib/src/callbacks.cpp")
  else()
    set(input "fvp_plugin.cpp")
  endif()
  if(NOT input IN_LIST fvp_sources)
    message(FATAL_ERROR "Unexpected FVP Windows source list: ${fvp_sources}")
  endif()
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${fvp_root}/${input}")
  file(READ "${fvp_root}/${input}" src)
  string(REPLACE "\r\n" "\n" src "${src}")
  if(part STREQUAL "callbacks")
    misa_replace("const auto type = int(CallbackType::Event);"
      [=[if (e.error == 0 && e.category == "decoder.video")
            misa::decoderOpened(handle, e.detail);
        const auto type = int(CallbackType::Event);]=])
    misa_replace("players.erase(it);" "players.erase(it); misa::forgetDecoder(handle);")
  else()
    foreach(snippet texture_methods texture_snapshot texture_handoff)
      set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${probe_dir}/${snippet}.inc")
      file(READ "${probe_dir}/${snippet}.inc" ${snippet})
    endforeach()
    misa_replace("int64_t textureId;" "int64_t textureId;\n${texture_snapshot}\n${texture_handoff}")
    misa_replace("TextureRegistrar* texRegistrar)" "TextureRegistrar* texRegistrar, bool reuse)")
    misa_replace("rt->GetDevice(&dev);" "probe.handle = handle; probe.reuse = reuse; rt->GetDevice(&dev);")
    misa_replace("flt_surface_desc.get(), this]" "flt_surface_desc.get(), this, texRegistrar]")
    misa_replace([=[scoped_lock lock(mtx);
                ctx->CopyResource(tex.Get(), rt.Get());
                ctx->Flush();]=]
      "if (submitFrame()) texRegistrar->MarkTextureFrameAvailable(textureId);")
    misa_replace("scoped_lock lock(mtx);\n            renderVideo();" "renderFrame();")
    misa_replace("if (method_call.method_name() == \"CreateRT\")" "${texture_methods}\n    if (method_call.method_name() == \"CreateRT\")")
    misa_replace("auto player = make_shared<TexturePlayer>(handle, tex, texture_registrar_);"
      [=[const auto* reuse = std::get_if<bool>(&args[flutter::EncodableValue("misaReuse")]);
      auto player = make_shared<TexturePlayer>(handle, tex, texture_registrar_, reuse && *reuse);]=])
  endif()
  list(REMOVE_ITEM fvp_sources "${input}")
  set(unit "${generated_dir}/${part}.cpp")
  file(WRITE "${unit}.in" "#include \"render_probe.h\"\n${src}")
  configure_file("${unit}.in" "${unit}" COPYONLY)
  list(APPEND fvp_sources "${unit}")
endforeach()
set_property(TARGET fvp_plugin PROPERTY SOURCES "${fvp_sources}")
target_include_directories(fvp_plugin PRIVATE "${probe_dir}" "${fvp_root}" "${fvp_root}/../lib/src")
