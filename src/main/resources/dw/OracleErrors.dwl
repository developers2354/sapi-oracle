%dw 2.0
/**
 * OracleErrors — extrae el mensaje de error TAL CUAL lo devuelve Oracle HCM
 * para mostrarlo al cliente en las notificaciones.
 *
 * Uso: import friendlyOracleError from dw::OracleErrors
 *      friendlyOracleError(vars.oracleErrorBody)   // body crudo (string JSON) de Oracle
 *
 * Body típico de Oracle:
 *   { "title": "...", "status": "400",
 *     "o:errorDetails": [ { "title": "...", "detail": "...", "o:errorCode": "ANC:::..." } ] }
 *
 * Devuelve el `detail` del primer o:errorDetails (el más completo), o el `title`,
 * tal como vienen de Oracle (sin traducir). Si no se puede parsear → genérico.
 */
import try from dw::Runtime

var GENERICO = "No se pudo procesar la solicitud en Oracle HCM. Por favor intenta de nuevo."

fun friendlyOracleError(rawBody) = do {
    var asStr     = (rawBody default "") as String
    var parsed    = (try(() -> read(asStr, "application/json")).result) default {}
    var obj       = if (parsed is Object) parsed else {}
    var det0      = ((obj."o:errorDetails" default []) [0]) default {}
    var det       = if (det0 is Object) det0 else {}
    var oracleMsg = (det.detail default (det.title default (obj.detail default (obj.title default "")))) as String
    ---
    if (!isEmpty(oracleMsg)) oracleMsg else GENERICO
}
