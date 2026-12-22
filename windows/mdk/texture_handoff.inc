    // Flutter can coalesce two notifications. Keep a private GPU copy only
    // on an actual overlap, never write the shared texture off the raster thread.
    ComPtr<ID3D11Texture2D> spare;
    bool allocationFailed = false;

    bool saveFrame() {
        if (allocationFailed) return false;
        if (!spare) {
            D3D11_TEXTURE2D_DESC desc{};
            rt->GetDesc(&desc);
            desc.MiscFlags = 0;
            desc.BindFlags = 0;
            ComPtr<ID3D11Device> device;
            rt->GetDevice(&device);
            if (FAILED(device->CreateTexture2D(&desc, nullptr, &spare))) {
                allocationFailed = true;
                return false;
            }
        }
        ctx->CopyResource(spare.Get(), rt.Get());
        return true;
    }

    void renderFrame() {
        scoped_lock lock(mtx);
        const auto begin = misa::RenderProbe::Clock::now();
        const bool preserved = probe.canSave(begin) && saveFrame();
        probe.rendered(renderVideo(), begin, preserved);
    }

    bool submitFrame() {
        scoped_lock lock(mtx);
        return probe.present([&](bool older) {
            ctx->CopyResource(tex.Get(), older ? spare.Get() : rt.Get());
            ctx->Flush();
        });
    }
