    flutter::EncodableValue snapshot() {
        // Polling on the platform thread must never wait for a GPU submission.
        std::unique_lock<std::mutex> lock(mtx, std::try_to_lock);
        using V = flutter::EncodableValue;
        if (!lock.owns_lock()) return V();
        const auto sample = probe;
        lock.unlock();
        return V(flutter::EncodableMap{
            {V("decoder"), V(misa::decoderName(sample.handle))},
            {V("textureWidth"), V(int(flt_surface_desc->width))},
            {V("textureHeight"), V(int(flt_surface_desc->height))},
            {V("elapsedUs"), V(misa::RenderProbe::us(sample.start))},
            {V("renders"), V(sample.renders)},
            {V("noFrame"), V(sample.noFrame)},
            {V("repeatedPts"), V(sample.repeatedPts)},
            {V("superseded"), V(sample.superseded)},
            {V("fastOverlaps"), V(sample.fastOverlaps)},
            {V("recovered"), V(sample.recovered)},
            {V("copies"), V(sample.copies)},
            {V("reused"), V(sample.reused)},
            {V("renderUs"), V(sample.renderUs)},
            {V("submitUs"), V(sample.submitUs)},
        });
    }
    misa::RenderProbe probe;
