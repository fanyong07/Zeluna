#ifndef ZELUNA_D3D_BOUNDARY_H_
#define ZELUNA_D3D_BOUNDARY_H_
#include <memory>

struct Resource {
  Resource() { ++mock::d3d; }
  ~Resource() { --mock::d3d; }
};
using ID3D11Device = Resource;
using ID3D11DeviceContext = Resource;
using ID3D11Texture2D = Resource;
namespace Microsoft::WRL {
template <typename T>
using ComPtr = std::shared_ptr<T>;
}
#endif
