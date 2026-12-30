#pragma once

#include "ActorSync.h"

// In a UCLASS constructor, e.g. ACTOR_SYNC_FIELD("open", bOpen, Elixir).
// Retains the compiled member check and the ordinary runtime binding array.
#define ACTOR_SYNC_FIELD(WireName, Member, Authority) \
    FActorSyncBinding(TEXT(WireName), GET_MEMBER_NAME_CHECKED(ThisClass, Member), EActorSyncWriter::Authority)
