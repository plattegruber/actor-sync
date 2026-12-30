#pragma once

#include "ActorSync.h"

namespace ActorSyncFields
{
    using Json = TSharedPtr<FJsonObject>;
    Json Child(const Json& Parent, const FString& Name);
    bool Install(UActorSyncComponent& Component, const Json& Contracts, const Json& Values,
                 bool Grant, FString& Error);
    bool Capture(UActorSyncComponent& Component, FJsonObject& Group);
}
