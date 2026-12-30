// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0
//
// Excerpt of include/nemo_speech/diar.h in NeMo-Speech.cpp 0.4.0: the
// configuration that nemo_speech_diar_create reads.
#ifndef SPEECHKIT_NEMO_SPEECH_DIAR_H
#define SPEECHKIT_NEMO_SPEECH_DIAR_H

#include <stddef.h>
#include <stdint.h>

typedef struct nemo_speech_diar_model_config {
    size_t size;
    const char* model_path;
    int32_t gpu;
    const char* preset;
    int32_t chunk_frames;
    int32_t right_context_frames;
    int32_t left_context_frames;
    int32_t fifo_frames;
    int32_t spkcache_frames;
    int32_t update_period_frames;
} nemo_speech_diar_model_config;

#endif
