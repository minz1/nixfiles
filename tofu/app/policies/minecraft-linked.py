if request.user.attributes.get("minecraft_uuid"):
    return True
ak_message("Link your Minecraft account first: https://auth.minz1.com/if/flow/minecraft-registration/ then open this page again.")
return False
