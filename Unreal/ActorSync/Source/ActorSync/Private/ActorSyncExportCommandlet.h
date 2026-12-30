#pragma once

#include "CoreMinimal.h"
#include "Commandlets/Commandlet.h"
#include "ActorSyncExportCommandlet.generated.h"

UCLASS()
class UActorSyncExportCommandlet : public UCommandlet
{
    GENERATED_BODY()
public:
    UActorSyncExportCommandlet();
    virtual int32 Main(const FString& Params) override;
};
