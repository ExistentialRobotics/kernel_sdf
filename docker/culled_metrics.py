"""Mesh metrics of a finished Replica run, with and without the culling of unseen parts. Not part of the demo.

The paper does not mention culling. This script shows how much the mesh metrics depend on it: a point is "seen" if it lies
in the image of at least one view and at most --eps behind the (noise-free) depth image, as in common Replica evaluations.

    python docker/culled_metrics.py /out/room0 /data room0
"""

import argparse
from pathlib import Path

import numpy as np
import open3d as o3d
from PIL import Image
from scipy.spatial import cKDTree


def seen(points: np.ndarray, scene: Path, step: int, eps: float) -> np.ndarray:
    poses = np.loadtxt(scene / "traj.txt").reshape(-1, 4, 4)
    out = np.zeros(len(points), dtype=bool)
    for i in range(0, len(poses), step):
        cam = (points - poses[i, :3, 3]) @ poses[i, :3, :3]
        front = np.flatnonzero(cam[:, 2] > 1e-3)
        u, v = np.rint(600.0 * cam[front, :2].T / cam[front, 2] + np.array([[599.5], [339.5]])).astype(int)
        keep = (u >= 0) & (u < 1200) & (v >= 0) & (v < 680)
        depth = np.asarray(Image.open(scene / "results" / f"depth{i:06d}.png")) / 6553.5
        index = front[keep]
        out[index[cam[index, 2] < depth[v[keep], u[keep]] + eps]] = True
    return out


def report(name: str, p: np.ndarray, q: np.ndarray, delta: float = 0.05) -> None:
    d_p, d_q = cKDTree(q).query(p, workers=2)[0], cKDTree(p).query(q, workers=2)[0]
    precision, recall = 100 * (d_p < delta).mean(), 100 * (d_q < delta).mean()
    f1 = 2 * precision * recall / (precision + recall)
    print(f"{name:32s} F1 {f1:6.2f}  precision {precision:6.2f}  recall {recall:6.2f}  "
          f"Chamfer-L1 {50 * (d_p.mean() + d_q.mean()):5.2f} cm")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("run", type=Path)
    parser.add_argument("data", type=Path)
    parser.add_argument("scene")
    parser.add_argument("--samples", type=int, default=500_000)
    parser.add_argument("--step", type=int, default=20, help="use every n-th view for the visibility")
    parser.add_argument("--eps", type=float, default=0.03)
    args = parser.parse_args()
    o3d.utility.random.seed(0)
    rec = o3d.io.read_triangle_mesh(str(args.run / "built_mesh.ply"))
    gt = o3d.io.read_triangle_mesh(str(args.data / f"{args.scene}_mesh.ply"))
    p, q = (np.asarray(m.sample_points_uniformly(args.samples).points) for m in (rec, gt))
    seen_p, seen_q = (seen(x, args.data / args.scene, args.step, args.eps) for x in (p, q))
    print(f"seen part of the ground truth: {100 * seen_q.mean():.1f} %")
    report("no culling", p, q)
    report("mesh culled", p[seen_p], q)
    report("mesh and ground truth culled", p[seen_p], q[seen_q])


if __name__ == "__main__":
    main()
