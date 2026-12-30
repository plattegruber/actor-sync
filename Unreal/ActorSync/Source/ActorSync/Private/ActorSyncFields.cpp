#include "ActorSyncFields.h"
#include "UObject/UnrealType.h"

namespace ActorSyncFields
{
    Json Child(const Json& Parent, const FString& Name)
    {
        const Json* Value = nullptr;
        return Parent && Parent->TryGetObjectField(Name,Value) && Value ? *Value : Json{};
    }

    FString PropertyType(const FProperty* P)
    {
        if (!P) return TEXT("missing");
        if (P->ArrayDim != 1) return TEXT("unsupported");
        if (P->IsA<FBoolProperty>()) return TEXT("boolean");
        if (P->IsA<FDoubleProperty>()) return TEXT("double");
        if (P->IsA<FInt64Property>()) return TEXT("integer");
        if (P->IsA<FStrProperty>()) return TEXT("string");
        return TEXT("unsupported");
    }

    FString WriterName(EActorSyncWriter Writer)
    {
        if (Writer == EActorSyncWriter::Elixir) return TEXT("elixir");
        if (Writer == EActorSyncWriter::UnrealWhileGranted) return TEXT("unreal_while_granted");
        return TEXT("unset");
    }

    static bool ValidValue(const Json& Values, const FString& Key, const FString& Type)
    {
        if (!Values) return false;
        if (Type == TEXT("boolean")) return Values->HasTypedField<EJson::Boolean>(Key);
        if (Type == TEXT("string") || Type == TEXT("entity_id"))
            return Values->HasTypedField<EJson::String>(Key);
        if (!Values->HasTypedField<EJson::Number>(Key)) return false;
        const double V = Values->GetNumberField(Key);
        if (!FMath::IsFinite(V) || FMath::Abs(V)>9007199254740991.) return false;
        return Type != TEXT("integer") || (V >= 0 && V == FMath::FloorToDouble(V));
    }

    bool Resolve(const UActorSyncComponent& C, UClass* OwnerClass, const Json& Contracts,
                 const Json& Values, bool Grant, TArray<FProperty*>& Resolved, FString& Error)
    {
        Resolved.Reset();
        const auto Schema = Child(Contracts,C.TypeKey);
        auto Fail = [&](const FString& Field,const FString& Reason)
        {
            Error = C.TypeKey + TEXT(".") + Field + TEXT(" (") + C.PersistentId + TEXT("): ") + Reason;
            return false;
        };
        if (!Schema || !OwnerClass) return Fail(TEXT("*"),TEXT("missing schema or owner"));
        TSet<FString> Keys;
        TSet<FName> Targets;
        // Validate the entire declaration before changing the first property.
        for (const auto& B : C.Bindings)
        {
            if (Keys.Contains(B.Field) || Targets.Contains(B.Property))
                return Fail(B.Field,TEXT("duplicate field or property ")+B.Property.ToString());
            const auto Rule = Child(Schema,B.Field);
            if (!Rule) return Fail(B.Field,TEXT("unknown field"));
            const bool Delegated = B.Writer == EActorSyncWriter::UnrealWhileGranted;
            const FString Actual = WriterName(B.Writer);
            const FString Expected = Rule->GetStringField(TEXT("writer"));
            if (Actual == TEXT("unset") || Actual != Expected)
                return Fail(B.Field, B.Property.ToString() + TEXT(" expected writer ") +
                    Expected + TEXT(", actual writer ") + Actual);
            // Only local declarations select a property. Never intern a wire name.
            FProperty* P = FindFProperty<FProperty>(OwnerClass,B.Property);
            const FString Type = Rule->GetStringField(TEXT("type"));
            const FString LocalType = PropertyType(P);
            if (!P || LocalType == TEXT("unsupported") ||
                (LocalType != Type && !(Type == TEXT("entity_id") && LocalType == TEXT("string"))))
                return Fail(B.Field,TEXT("missing or incompatible property ")+B.Property.ToString());
            if ((!Grant || Delegated) && !ValidValue(Values,B.Field,Type))
                return Fail(B.Field,TEXT("missing or incompatible value"));
            Keys.Add(B.Field);
            Targets.Add(B.Property);
            Resolved.Add(P);
        }
        for (const auto& Pair : Schema->Values)
        {
            const FString Key(*Pair.Key);
            if (Keys.Contains(Key)) continue;
            return Fail(Key,TEXT("missing property binding"));
        }
        return true;
    }

    bool Install(UActorSyncComponent& C, const Json& Contracts, const Json& Values,
                 bool Grant, FString& Error)
    {
        TArray<FProperty*> Resolved;
        UClass* OwnerClass = IsValid(C.GetOwner()) ? C.GetOwner()->GetClass() : nullptr;
        if (!Resolve(C,OwnerClass,Contracts,Values,Grant,Resolved,Error)) return false;
        for (int32 I=0; I<C.Bindings.Num(); ++I)
        {
            const auto& B = C.Bindings[I];
            const bool Delegated = B.Writer == EActorSyncWriter::UnrealWhileGranted;
            if (Grant ? !Delegated : (Delegated && C.HasGrant)) continue;
            auto* P = Resolved[I];
            if (auto* Bool = CastField<FBoolProperty>(P))
                Bool->SetPropertyValue_InContainer(C.GetOwner(),Values->GetBoolField(B.Field));
            else if (auto* Number = CastField<FDoubleProperty>(P))
                Number->SetPropertyValue_InContainer(C.GetOwner(),Values->GetNumberField(B.Field));
            else if (auto* Integer = CastField<FInt64Property>(P))
                Integer->SetPropertyValue_InContainer(C.GetOwner(),static_cast<int64>(Values->GetNumberField(B.Field)));
            else if (auto* String = CastField<FStrProperty>(P))
                String->SetPropertyValue_InContainer(C.GetOwner(),Values->GetStringField(B.Field));
        }
        return true;
    }

    static bool Matches(const UObject* Owner, FProperty* P, const Json& Values, const FString& Field)
    {
        if (auto* Bool = CastField<FBoolProperty>(P))
            return Bool->GetPropertyValue_InContainer(Owner) == Values->GetBoolField(Field);
        if (auto* Number = CastField<FDoubleProperty>(P))
            return Number->GetPropertyValue_InContainer(Owner) == Values->GetNumberField(Field);
        if (auto* Integer = CastField<FInt64Property>(P))
            return Integer->GetPropertyValue_InContainer(Owner) == static_cast<int64>(Values->GetNumberField(Field));
        if (auto* String = CastField<FStrProperty>(P))
            return String->GetPropertyValue_InContainer(Owner).Equals(Values->GetStringField(Field), ESearchCase::CaseSensitive);
        return false;
    }

    int32 CheckDrift(const UActorSyncComponent& C, const UObject* Owner, const Json& Contracts,
                     const Json& Values, double Now, TMap<FString,double>& NextWarning)
    {
        TArray<FProperty*> Resolved;
        FString Error;
        if (!Resolve(C,Owner->GetClass(),Contracts,Values,false,Resolved,Error)) return -1;
        int32 Count = 0;
        for (int32 I = 0; I < C.Bindings.Num(); ++I)
        {
            const auto& B = C.Bindings[I];
            if (B.Writer != EActorSyncWriter::Elixir || Matches(Owner,Resolved[I],Values,B.Field)) continue;
            ++Count;
            const double* Next = NextWarning.Find(B.Field);
            if (Next && Now < *Next) continue;
            NextWarning.Add(B.Field, Now + 5.);
            UE_LOG(LogTemp, Warning, TEXT("ActorSync drift id=%s field=%s property=%s expected writer=elixir"),
                *C.PersistentId, *B.Field, *B.Property.ToString());
        }
        return Count;
    }

    bool Capture(UActorSyncComponent& C, FJsonObject& Group)
    {
        if (!C.HasGrant || !IsValid(C.GetOwner())) return false;
        Json Values;
        for (const auto& B : C.Bindings)
        {
            if (B.Writer != EActorSyncWriter::UnrealWhileGranted) continue;
            if (!Values) Values = MakeShared<FJsonObject>();
            FProperty* P = FindFProperty<FProperty>(C.GetOwner()->GetClass(),B.Property);
            if (auto* Bool = CastField<FBoolProperty>(P))
                Values->SetBoolField(B.Field,Bool->GetPropertyValue_InContainer(C.GetOwner()));
            else if (auto* Number = CastField<FDoubleProperty>(P))
            {
                const double V = Number->GetPropertyValue_InContainer(C.GetOwner());
                if (!FMath::IsFinite(V) || FMath::Abs(V)>9007199254740991.) return false;
                Values->SetNumberField(B.Field,V);
            }
            else if (auto* Integer = CastField<FInt64Property>(P))
            {
                const int64 V = Integer->GetPropertyValue_InContainer(C.GetOwner());
                if (V<0 || V>9007199254740991LL) return false;
                Values->SetNumberField(B.Field,static_cast<double>(V));
            }
            else if (auto* String = CastField<FStrProperty>(P))
                Values->SetStringField(B.Field,String->GetPropertyValue_InContainer(C.GetOwner()));
            else return false;
        }
        if (Values) Group.SetObjectField(C.PersistentId,Values);
        return true;
    }
}
