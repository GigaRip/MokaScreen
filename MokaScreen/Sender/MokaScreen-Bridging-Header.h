// -----------------------------------------------------------------------------
// Copyright © 2026 GigaRip LLC.
//
// Licensed under the MIT License or the Apache License, Version 2.0, at your
// option. See LICENSE-MIT and LICENSE-APACHE in the repository root.
//
// SPDX-License-Identifier: MIT OR Apache-2.0
// -----------------------------------------------------------------------------

#import "CGVirtualDisplayPrivate.h"

// RDMA over Thunderbolt (TN3205): Apple's Verbs API, linked from librdma with -lrdma.
#include <infiniband/verbs.h>
