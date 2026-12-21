using Org.BouncyCastle.Math.EC.Rfc8032;
using System.Security.Cryptography;

// Release-host tool only. Never referenced by the application.
var keyPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config", "daypick-release", "ed25519.key");
var key = File.ReadAllBytes(keyPath);
try
{
    byte[] expected = Convert.FromBase64String(args[1]), actual = new byte[32], signature = new byte[64];
    if (key.Length != 32) throw new InvalidDataException();
    Ed25519.GeneratePublicKey(key, 0, actual, 0);
    if (!actual.SequenceEqual(expected)) throw new InvalidDataException("发布公钥不匹配。");
    var archive = File.ReadAllBytes(args[0]);
    Ed25519.Sign(key, 0, archive, 0, archive.Length, signature, 0);
    if (!Ed25519.Verify(signature, 0, expected, 0, archive, 0, archive.Length)) throw new InvalidDataException();
    File.WriteAllBytes(args[0] + ".sig", signature);
}
finally { CryptographicOperations.ZeroMemory(key); }
