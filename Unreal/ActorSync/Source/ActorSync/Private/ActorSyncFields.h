#pragma once

#include "ActorSync.h"

namespace ActorSyncFields
{
    using Json = TSharedPtr<FJsonObject>;
    Json Child(const Json& Parent, const FString& Name);
    bool Resolve(const UActorSyncComponent& Component, UClass* OwnerClass, const Json& Contracts,
                 const Json& Values, bool Grant, TArray<FProperty*>& Resolved, FString& Error);
    bool Install(UActorSyncComponent& Component, const Json& Contracts, const Json& Values,
                 bool Grant, FString& Error);
    bool Capture(UActorSyncComponent& Component, FJsonObject& Group);
}
