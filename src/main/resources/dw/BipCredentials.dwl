%dw 2.0
/**
 * BipCredentials: valida y arma las credenciales de Oracle BI Publisher.
 *
 * Los valores NO viven en el código ni en los YAML: son propiedades seguras de
 * Runtime Manager (declaradas en mule-artifact.json → secureProperties).
 * Si falta alguna, se corta la ejecución con un error claro en lugar de llamar a BIP
 * con credenciales vacías.
 *
 * p() solo existe en las expresiones de Mule, no dentro de un módulo .dwl; por eso
 * quien llama lee la propiedad con p() y la pasa como argumento.
 *
 * Uso (en la expresión del XML):
 *   import dw::BipCredentials
 *   BipCredentials::basicAuthHeader(p('bip.user'), p('bip.password'))  // encabezado Authorization
 *   BipCredentials::bipUser(p('bip.user'))                             // pub#userID del sobre SOAP
 *   BipCredentials::bipSecret(p('bip.password'))                       // credencial del sobre SOAP
 */
import toBase64 from dw::core::Binaries
import fail from dw::Runtime

fun bipUser(value): String =
    (value default fail("Falta la propiedad segura bip.user en Runtime Manager")) as String

fun bipSecret(value): String =
    (value default fail("Falta la credencial segura de BI Publisher en Runtime Manager")) as String

fun basicAuthHeader(user, secret): String =
    "Basic " ++ toBase64((bipUser(user) ++ ":" ++ bipSecret(secret)) as Binary)
