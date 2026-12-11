import { NextResponse } from "next/server";

/**
 * Commit da imagem no ar. O workflow de deploy chama esta rota depois do webhook do Portainer e só
 * fica verde quando ela devolve o commit do push: um 2xx do webhook não prova que o container trocou.
 *
 * Fica fora do basic auth (middleware.ts): o workflow não tem a senha da TV, e um hash de commit não
 * é dado nenhum. `APP_COMMIT` vem do build-arg `GIT_SHA` (Dockerfile); fora da imagem, é nulo.
 */
export const dynamic = "force-dynamic";

export function GET() {
  return NextResponse.json(
    { commit: process.env.APP_COMMIT || null },
    { headers: { "Cache-Control": "no-store" } },
  );
}
