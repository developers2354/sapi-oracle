%dw 2.0
/**
 * BipCredentials: único punto donde se leen las credenciales de Oracle BI Publisher.
 *
 * Los valores NO viven en el código ni en los YAML: son propiedades seguras de
 * Runtime Manager (declaradas en mule-artifact.json → secureProperties).
 * Si falta alguna, se corta la ejecución con un error claro en lugar de llamar a BIP
 * con credenciales vacías.
 *
 * Uso:
 *   import dw::BipCredentials
 *   BipCredentials::basicAuthHeader()   // encabezado Authorization
 *   BipCredentials::bipUser()           // pub#userID del sobre SOAP
 *   BipCredentials::bipSecret()         // credencial del sobre SOAP
 */
import toBase64 from dw::core::Binaries
import fail from dw::Runtime

fun bipUser(): String =
    (p('bip.user') default fail("Falta la propiedad segura bip.user en Runtime Manager")) as String

fun bipSecret(): String =
    (p('bip.password') default fail("Falta la credencial segura de BI Publisher en Runtime Manager")) as String

fun basicAuthHeader(): String =
    "Basic " ++ toBase64((bipUser() ++ ":" ++ bipSecret()) as Binary)
