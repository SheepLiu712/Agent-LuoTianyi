import { server_config } from "../../config/index";
import type { AccountSession } from "../account/credentials";

export type Key = "address" | "expression" | "wish" | "proposal";
export type Target = Exclude<Key, "proposal"> | "agreement";
export type Values = Record<Target, string | null>;
export type Draft = Partial<Record<Key, string>>;
export interface Result {
  revision?: string;
  effective?: Values;
  decisions?: Partial<Record<Key, "accepted" | "rejected">>;
  source?: "system" | "tianyi";
  message?: string;
  fields?: Key[];
  code?: string;
  agreement_change?: string;
  trace_id?: string;
}

export async function preferenceRequest(
  session: AccountSession,
  revision?: string,
  edit?: Draft | Target,
): Promise<Result> {
  const auth = {
    username: session.username,
    token: session.token,
    character_id: "luotianyi",
  };
  async function post(action: string, data: object): Promise<Result> {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 35000);
    try {
      const response = await fetch(
        server_config.BASE_URL + "/preference/v2/" + action,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ ...auth, ...data }),
          signal: controller.signal,
        },
      );
      if (!response.ok) throw new Error("偏好请求失败");
      const result = await response.json();
      if (!result?.effective && !result?.code) throw new Error("结果不完整");
      return result;
    } finally {
      clearTimeout(timer);
    }
  }
  if (!edit) return post("get", {});
  const request_id = Date.now() + "-" + Math.random().toString(36).slice(2);
  const clear = typeof edit === "string";
  try {
    const result = await post(clear ? "clear" : "submit", {
      base_revision: revision,
      request_id,
      ...(clear ? { target: edit } : { changes: edit }),
    });
    if (result.code !== "PROCESSING") return result;
  } catch {
    /* 响应丢失时只查询原编号 */
  }
  for (let i = 0; i < 32; i++) {
    const result = await post("result", { request_id });
    if (result.code !== "PROCESSING") return result;
    await new Promise((resolve) => setTimeout(resolve, 1000));
  }
  throw new Error("结果尚未确认");
}
