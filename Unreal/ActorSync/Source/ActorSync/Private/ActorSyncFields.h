#pragma once

#include "ActorSync.h"

namespace ActorSyncFields
{
    using Json = TSharedPtr<FJsonObject>;
    Json Child(const Json& Parent, const FString& Name);
    FString PropertyType(const FProperty* Property);
    FString WriterName(EActorSyncWriter Writer);
    bool Resolve(const UActorSyncComponent& Component, UClass* OwnerClass, const Json& Contracts,
                 const Json& Values, bool Grant, TArray<FProperty*>& Resolved, FString& Error);
    bool Install(UActorSyncComponent& Component, const Json& Contracts, const Json& Values,
                 bool Grant, FString& Error);
    bool Capture(UActorSyncComponent& Component, FJsonObject& Group);
}
