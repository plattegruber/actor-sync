#pragma once

// Unreal origin shifts are integral centimeters. Keep wire values in doubles.
namespace ActorSyncSpace
{
    template<typename Vector>
    Vector Local(const Vector& WorldMeters, const Vector& OriginCm)
    {
        return WorldMeters * 100.0 - OriginCm;
    }

    template<typename Vector>
    Vector World(const Vector& LocalCm, const Vector& OriginCm)
    {
        return (LocalCm + OriginCm) / 100.0;
    }

    template<typename Vector>
    Vector Velocity(const Vector& WorldMetersPerSecond, const Vector& OriginMetersPerSecond)
    {
        return (WorldMetersPerSecond - OriginMetersPerSecond) * 100.0;
    }

    inline bool LeaseSafe(double Now, double PingSent, double LeaseSeconds)
    {
        return Now >= PingSent && Now - PingSent < 0.8 * LeaseSeconds;
    }
}
