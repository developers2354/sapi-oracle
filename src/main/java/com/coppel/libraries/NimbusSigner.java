package com.coppel.libraries;

import com.nimbusds.jose.*;
import com.nimbusds.jose.crypto.*;
import com.nimbusds.jose.jwk.*;

public class NimbusSigner {

    public static String signJWT(String headerJson, String payloadJson, String privateKeyPEM) throws Exception {
        
        // 1. Convertir el String PEM a una llave JWK de Nimbus
        JWK jwk = JWK.parseFromPEMEncodedObjects(privateKeyPEM);
        RSAKey rsaKey = jwk.toRSAKey();

        // 2. Crear el firmador con la llave privada
        JWSSigner signer = new RSASSASigner(rsaKey);

        // 3. Parsear los strings JSON de Header y Payload
        JWSHeader header = JWSHeader.parse(headerJson);
        Payload payload = new Payload(payloadJson);

        // 4. Crear el objeto JWS
        JWSObject jwsObject = new JWSObject(header, payload);

        // 5. Firmar
        jwsObject.sign(signer);

        // 6. Retornar el token completo serializado (Header.Payload.Signature)
        return jwsObject.serialize();
    }
}