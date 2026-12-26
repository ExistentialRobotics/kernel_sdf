"""Extract depth images and poses from the Cow and Lady bag for erl_geometry::CowAndLady, without ROS.

Same output as src/erl_geometry/scripts/rosbag_extract_cow_and_lady.py (which needs ROS 1 and Open3D), except that
the unused .ply clouds are not written and the poses are interpolated here instead of by tf2:
<out>/depth/<seq>.png (mm), <out>/color/<seq>.png, <out>/poses.dat, one row per cloud:
seq, bag time, header time, x, y, z, qx, qy, qz, qw. cow_and_lady_gt.ply has to be copied to <out> by the user.
"""

import argparse
from pathlib import Path

import numpy as np
from PIL import Image
from rosbags.highlevel import AnyReader
from scipy.spatial.transform import Rotation, Slerp

TF_TOPIC = "/kinect/vrpn_client/estimated_transform"
PC_TOPIC = "/camera/depth_registered/points"


def stamp_ns(header) -> int:
    return header.stamp.sec * 1_000_000_000 + header.stamp.nanosec


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("bag", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    for name in ("depth", "color"):
        (args.output / name).mkdir(parents=True, exist_ok=True)

    tf_rows, clouds = [], []
    with AnyReader([args.bag]) as reader:
        # One pass over the file: the poses are matched to the clouds afterwards.
        for con, bag_time, raw in reader.messages([c for c in reader.connections if c.topic in (TF_TOPIC, PC_TOPIC)]):
            msg = reader.deserialize(raw, con.msgtype)
            if con.topic == TF_TOPIC:
                t, q = msg.transform.translation, msg.transform.rotation
                tf_rows.append((stamp_ns(msg.header), t.x, t.y, t.z, q.x, q.y, q.z, q.w))
                continue
            seq = msg.header.seq
            clouds.append((seq, bag_time, stamp_ns(msg.header)))
            data = np.frombuffer(msg.data, dtype=np.uint8).reshape(msg.height, msg.width, 32)
            depth = data[:, :, 8:12].copy().view(np.float32)[:, :, 0]
            depth = np.where(np.isfinite(depth), depth, 0.0)
            Image.fromarray((depth * 1000.0).astype(np.uint16)).save(args.output / "depth" / f"{seq}.png", compress_level=1)
            Image.fromarray(data[:, :, 18:15:-1].copy()).save(args.output / "color" / f"{seq}.png", compress_level=1)

    times, first = np.unique(np.array([r[0] for r in tf_rows], dtype=np.int64), return_index=True)
    values = np.array([r[1:] for r in tf_rows])[first]
    rel = (times - times[0]) * 1e-9
    slerp = Slerp(rel, Rotation.from_quat(values[:, 3:]))
    rows = []
    for seq, bag_time, stamp in clouds:
        if stamp < times[0] or stamp > times[-1]:
            print(f"cloud {seq}: no pose, skipped")
            continue
        sec = (stamp - times[0]) * 1e-9
        rows.append([seq, bag_time, stamp, *(np.interp(sec, rel, values[:, k]) for k in range(3)), *slerp(sec).as_quat()])

    table = np.array(sorted(rows), dtype=np.float64)
    with open(args.output / "poses.dat", "wb") as f:
        f.write(np.int64(table.size).tobytes())
        f.write(np.array(table.shape[::-1], dtype=np.int64).tobytes())
        f.write(table.tobytes())
    print(f"{len(table)} clouds")


if __name__ == "__main__":
    main()
