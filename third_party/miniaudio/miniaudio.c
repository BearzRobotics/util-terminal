// SPDX-License-Identifier: GPL-2.0-or-later
// Compiles the single-header miniaudio library (public domain / MIT-0) into
// one object. util-terminal uses it only to play PCM it already decoded, so
// everything not needed for that is switched off: fewer backends, no decoders
// (ffmpeg, run as a child process, decodes), no encoders, no resource manager,
// no engine, no generation or node graph.
#define MA_NO_DECODING
#define MA_NO_ENCODING
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#define MA_NO_ENGINE
#define MA_NO_GENERATION
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"
