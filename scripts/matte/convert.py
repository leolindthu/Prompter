"""Makes the Core ML files of the person search from Alibaba's video matting model
(ModelScope iic/cv_effnetv2_video-human-matting, Apache License 2.0).
Usage: convert.py model.pt tall|wide out.mlpackage
model.pt: pytorch_model.pt of that model. The folder vhm next to this file: modelscope 1.40.3, modelscope/models/cv/video_human_matting/models.
Made with torch 2.7.0 and coremltools 9.0. "wide" is only for the wide test film (bench/blur/wide.mlmodel, same weights)."""
import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np, torch, coremltools as ct
from torch.nn import functional as F
from vhm.matting import MattingNetwork
weights, kind, out = sys.argv[1:4]
W, H, w, h = (540, 960, 288, 512) if kind == "tall" else (960, 540, 512, 288)

class Matte(torch.nn.Module):
    def __init__(self, net):
        super().__init__()
        self.net = net
    def forward(self, picture, r0, r1, r2, r3):
        n = self.net
        small = F.interpolate(picture, size=(h, w), mode="bilinear", align_corners=False)
        f1, f2, f3, f4 = n.backbone(small)
        hid, a, b, c, d = n.decoder(small, f1, f2, f3, n.aspp(f4), r0, r1, r2, r3)
        rest, person = n.project_mat(hid).split([3, 1], dim=-3)
        _, person = n.refiner(picture, small, rest, person, hid)
        return person.clamp(0.0, 1.0) * 255, a, b, c, d

net = MattingNetwork()
p = torch.load(weights, map_location="cpu", weights_only=True)
net.load_state_dict(p.get("model_state_dict", p), strict=True)
net.eval()
x = torch.rand(1, 3, H, W)
with torch.no_grad():
    first = net(x, downsample_ratio=512 / 960)
states = [torch.zeros_like(r) for r in first[1:]]
print([tuple(s.shape) for s in states])
m = Matte(net).eval()
with torch.no_grad():
    print("same as the original:", float((m(x, *states)[0] / 255 - first[0]).abs().max()))
    traced = torch.jit.trace(m, (x, *states))
model = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17, compute_precision=ct.precision.FLOAT16,
    inputs=[ct.ImageType("picture", shape=x.shape, scale=1 / 255, color_layout=ct.colorlayout.BGR)]
         + [ct.TensorType(f"r{i}", shape=s.shape, dtype=np.float16) for i, s in enumerate(states)],
    outputs=[ct.ImageType("person", color_layout=ct.colorlayout.GRAYSCALE)] + [ct.TensorType(f"n{i}", dtype=np.float16) for i in range(4)])
model.author, model.license = "Alibaba DAMO, cv_effnetv2_video-human-matting", "Apache License 2.0"
model.save(out)
