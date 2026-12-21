#include "dir/outer.hlsli"

RWTexture2D<float4> dst : register(u0);

[numthreads(1, 1, 1)]
void entry(uint3 id : SV_DispatchThreadID) {
    dst[id.xy] = float4(NEIGHBOR, FOUND, DEFINED, TEXT);
}
